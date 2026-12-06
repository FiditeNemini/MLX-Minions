# Self-evolution: improvement memory, adapters, and the loops around them

Status: roadmap (28 Nov 2026, user: "start"; D-082). Slice 1 built: improvement memory for
Improve an agent. Everything else here is planned.

## Goal

Find out how good local AI on one Mac can get when the harness improves itself: measured on
fixed benchmarks the system never trains or tunes on, with every change approved by the user.
Small models (4B/9B) build and test the plumbing now; Qwen3.8 27B, Inkling2 Mini and
Qwen3.8-Flash-Next are the intended proposers and workers later.

## Sources

- **Self-Improvement Memory** (arXiv 2611.18856, Google; repo google-research/harness2,
  Apache-2.0): a frozen worker model in an editable harness; an optimiser proposes edits, a
  selector screens them, edits are tested on an evolve split with a held-out split never shown to
  the optimiser. The memory ("SIM") is for the optimiser: grouped by **root-cause hypothesis**,
  each entry `(edit + rationale, predicted vs observed outcome, provenance)`, the prediction
  logged before evaluation. Reported: continual improvement instead of cold starts (9 of 10
  paired coding runs, +2.4 points); memory from one model helped another (+3.6 to +11.3). Uses
  frontier API models; small models not isolated. Parts read from a summary, not verbatim.
- **harness-hub** (Hugging Face): LoRA adapters (PEFT, ~640 MB for Qwen3.8-27B) trained with RL
  (GRPO) in one harness's environments. Qwen3.8-27B-pi-adapted: SWE-bench Pro 39 → 65 %,
  Terminal-Bench 2.1 40 → 56 %, thinking off, ~4.5× fewer tokens. Adapters are harness-specific:
  the recipe carries over, the weights don't.

## The loops (one evidence base, different speeds)

| Loop | Changes | Speed | State |
|---|---|---|---|
| Tuning (RT-005) | sampling per model and task type | minutes | built; **memory built (SE-001b)** |
| Harness memory (SE-001) | instructions, skills, toolsets, settings | hours | **slice 1 built (instructions)** |
| Code | MLX-Minions' own Swift, via the Coding team and reviewed apply | days | partly (team exists) |
| Adapters (SE-003..005) | a LoRA per agent on one loaded base model | days to weeks | planned |

All loops read the same evidence (real tasks, failures, verified outcomes) and write to the same
memory. Each proposes; each is measured on cases it didn't learn from; the user approves.

## Rules (by code, not by prompt)

- Nothing applies itself. Approval buttons are the user's.
- The improver can't widen grants, egress or the sandbox, and runs under the same rules as tasks.
- Held-out results are recorded but never reach a proposer: `ImprovementMemory.digest` leaves
  them out, and that is tested.
- Labels for training come from checks (tests, answer keys, user acceptance), not from a model
  grading itself.
- A fixed outside benchmark set, never generated or trained on, is the measure of progress.
- Training on own outputs can narrow a model: only verified successes, base model kept for
  comparison.

## Storage: one database

`minions.sqlite` holds the whole history: hypotheses, attempts, predictions and outcomes,
provenance, later adapter lineage and evaluations. Adapter weights stay as `.safetensors` files
in the models folder, recorded by SHA-256 (hundreds of MB per adapter as blobs would make backup
and loading painful).

## Slice 1 (built): improvement memory for Improve an agent

- Tables (`improvement-001-memory`, its own migration chain): `improvement_hypotheses` (scope,
  root cause, status) and `improvement_attempts` (target, change, prediction, observed outcome,
  decision, provenance).
- The Coach now also states a **cause** and which failed cases it **expects to fix**, before
  any measuring. After a run, every round becomes an attempt with cases fixed and broken against
  the version it built on; rounds that didn't beat it are `discarded`, the best waits for the
  user (`accepted` / `rejected`).
- The next run's Coach reads a bounded digest of the agent's memory: what was tried, whether it
  helped, and what the user decided, newest first. Within-run "already tried" stays as before.
- A hypothesis is `confirmed` once one of its attempts is accepted.

## SE-001b (built, 30 Nov): the Tuner reads and writes the memory

- Scope `.model(id, taskType)`. Before asking, `TuningRun` puts `ImprovementMemory.digest` of
  that scope in the brief (never held-out results: the digest leaves them out, and the brief
  test checks it); the system prompt asks for an optional `"cause"` and to build on what helped.
- After measuring, `TuningRun.remember` records the proposal as an attempt with the **same id**
  as the proposal: target `modelSettings`, change = the proposal's summary, observed = the
  benchmark without hold-out cases (hold-out stored in its own fields), pending when the gate
  accepts it, else discarded. A missing cause falls back to the change (one hypothesis per change).
- `TuningDecision.approve` / `reject` decide the attempt (accepting confirms the cause);
  proposals from before the memory, and rollbacks, have no attempt and decide as before.
- Not yet: cases fixed/broken per proposal (the bench report has per-case grades; the Tuner's
  evidence keeps only summaries), a rollback refuting its cause.

## SE-002 (built, 30 Nov): problems mined from real tasks

- `ProblemMiner.mine`: the agent's own finished tasks (failed: the loop's fixed failure phrases →
  `step_limit`, `token_limit`, `time_limit`, `empty_reply`, `unreadable_tool_calls`,
  `stopped_for_risk`, else `other_failure`) and its **denied** audit entries for those tasks
  (`tool_not_granted`, `unknown_tool`, `bad_tool_arguments`, `malformed_tool_call` with the
  entry's count, `web_refused`). One row per (agent, kind, task) with a count; labels only.
- `improvement_evidence` (migration `improvement-002-evidence`): mining again updates the count;
  `hypothesis_id` is there for SE-006 to link evidence to causes (nothing links it yet).
- `ProblemMiner.refresh` (latest 50 finished tasks) runs when Improve starts; its bounded digest
  (≤ 1,200 bytes, most frequent first) is a separate section of the Coach's prompt.
- Not yet: compactions as evidence (they are thread notes, not audit entries), cancelled tasks,
  the Tuner reading evidence for its model.

## SE-001c, first part (built, 30 Nov): Improve ▸ Memory

`ImprovementMemoryOverview` (presentation) turns the agent's entries and evidence into rows:
problems by kind (tasks, times), causes newest first with status, attempts with "base → passed
of total; expected to fix n, fixed m; held-out a of b" and the decision. Held-out is shown to the
user (the measure) and still never reaches a proposer. Opening the tab mines first. Left for
SE-001c: k candidates + selector, consolidation into lessons, the Tuner's memory on its page.

## SE-001c, second part (built, 30 Nov): k candidates and a selector

- `improve(candidates: 1...3, refuted:)`: each round asks the Coach up to k times, each later call
  listing "Already proposed this round"; `ImprovementLoop.screen` drops a candidate whose change
  key matches `ImprovementMemory.refutedChanges` (attempts under a refuted cause, rejected ones,
  and ones that didn't beat their base) or this run's earlier changes, or repeats a sibling's
  instructions; survivors are all measured, the round's best is kept.
- `ImprovementRound.round` groups siblings; `ImprovementMemory.attempts(from:)` measures every
  sibling against the same base. Left: consolidation of the memory into short lessons.

## SE-006 slice 1 (built, 30 Nov): the Improver

- `Capability.improvement` (grant chip "Improvement"): `read_improvement_memory` (no argument:
  every agent with counts of causes, problem tasks and waiting proposals; with a name: its
  current instructions, `ImprovementMemory.digest`, `ProblemMiner.refresh` digest, waiting
  proposals) and `propose_improvement {agent, cause, change, instructions}` → an
  `improver_proposals` row (migration `improvement-003-proposals`), pending. Refused: itself,
  unknown agents, empty or unchanged instructions, over 2,000 / 16 KiB bytes.
- Default team: **Improver** (Harness Improvement), grants exactly `[.improvement]`.
- App: Improve ▸ Memory shows "Proposed by the Improver" cards; **Measure on the Answer Key** runs
  `ImprovementLoop.measure(candidate:against:cases:)` (one round, no Coach) and records it in
  the memory like a Coach round, then the usual Accept/Reject; **Dismiss**.
- Live (9B, scratch data): 6 tool calls, 35.7 s; it picked the agent with a confirmed cause and
  step-limit failures, cited the accepted and rejected attempts, filed one proposal; nothing
  changed. Not yet: task-history search, Help and Feedback read tools, a proposal list outside
  the Improve sheet, linking evidence to causes, the Tuner's settings as proposal targets.

## SE-006 slice 2 (built, 30 Nov): task history for the Improver (D-095)

- `search_task_history {query?, agent?, outcome?, limit?}` and `read_task_history {task_id}`,
  `requires: .improvement`, in `ImproverTools`. Finished tasks only, never the caller's own;
  bounded (`maxTaskReadBytes` 12 KiB) and fenced as data; reasoning notes are not shown.
- The overview points at them; the built-in Improver instructions read 2–3 failed tasks before
  naming a cause and quote them.
- Not yet: Help and Feedback readers (content: review first), linking evidence to causes.

## SE-006 slice 3 and SE-001c lessons (built, 1 Dec; D-099, D-100)

- `read_feedback` (reports the user shared from Help & Feedback ▸ Share with the Improver;
  `improver_feedback`, migration `improvement-004-notes-lessons`) and `search_help` (the Help
  corpus through `HelpSearching`, which `MinionsEngine(help:)` takes; app and CLI pass
  `HelpRetriever`). `propose_improvement {evidence: [task ids]}`: the target agent's finished
  tasks only; cited tasks count as evidence. Refusals say nothing was saved.
- Lessons: `ImprovementLoop.draftLessons(memory:causes:ruledOut:)` → ≤ 5 lessons; a lesson must
  cite a non-refuted cause (by code: the 9B and 4B turned a refuted cause into advice when only
  told not to). `improvement_lessons` (proposed / kept / discarded);
  `ImprovementMemory.digest(scope:memory:limit:)` puts kept lessons first for the Coach, the
  Improver and the Tuner. Improve ▸ Memory ▸ Lessons; `minions-mlx lessons --data --agent`.
- Live (9B, copy of the user's data + seeded Coder memory + one shared report): lessons in
  3–9 s; the Improver used every tool and filed a proposal citing 3–4 tasks in ~2 min, twice,
  after two guardrails (refusal wording; an empty agent search says not to repeat it).
- Model comparison (same copy): lessons came out the same on the 4B, 9B and 120B once the code
  rule was in; the Improver on the 120B (GGUF) took 15–17 calls / ~3.5 min against ~10 / ~2 min
  on the 9B, read more tasks, and found a second, different problem (Story Researcher claiming
  "verified" without a tool result). Inkling2 Mini (`inkling2_loop`, oMLX `oQ8e` with nvfp4
  experts) doesn't load: mlx-swift-lm 3.33 lacks the architecture (upstream PR #821, open).
- Not yet: linking mined evidence rows to causes (`hypothesis_id`), the Tuner's lessons on its
  page, lessons for model scopes.

## SE-004 (built, 1 Dec; D-102): training traces

- `TraceDataset.build(stores:agentID:)` looks at every finished task and either includes it as a
  `TraceRecord` (`minions.trace.v1`) or counts why not (`TraceExclusion`). `assess` is pure.
- **Verified by a check only:** the user applied files from it (reviewed apply) or kept it
  (`trace_verdicts`; `TraceDataset.setVerdict`, audited). Rejected beats applied. Left out: not
  completed, unverified, high risk flag, benchmark prompt (whole, or contained when 80+
  characters), no assistant turn.
- **Labels:** checks, files applied, mined problems (labels and counts), causes linked through
  evidence (`hypothesis_id`) or a proposal citing the task, low risk flags.
- **Format:** chat JSON Lines, OpenAI-style tool calls. System message = the agent's
  instructions at task time + the loop's tool line (skills and profile prompt not recorded per
  task). Reasoning, images and tool schemas left out. New file, owner-only, `traces_exported`
  audit entry.
- CLI: `minions traces list --data <folder> [--agent]`, `minions traces mark --data <folder>
  <task> --keep|--reject|--clear`, `minions traces export --data <folder> --out x.jsonl`.
- Tried on a copy of the user's data: 8 finished tasks, 0 verified until one was kept; export
  wrote one 14-message trace; a second export to the same file was refused.
- App (2 Dec, D-103): Training Example menu in the task thread header (Keep / Don't Use / Clear,
  with the reason it is in or out).
- Not yet: tool schemas per
  task, bench-passing tasks as a third check, a held-out split by task.

## The Improver agent (design) (user's question, 28 Nov)

One agent orchestrates: an **Improver** in the Harness Improvement team, the specialist in
improving the harness, on the biggest available model (workers stay fast). Its powers are grants,
not prompt: read-only tools over the improvement memory, task history (Safety Monitor search),
the in-app Help corpus and Feedback/feature requests; its only write is a **proposal card**
(like Tuning and Toolsets ▸ Proposed). It delegates candidate writing to the Coach and grading to
the Verifier; the controller runs evaluations and keeps held-out results from it. It can never
apply a change, widen grants or touch sandbox and egress rules.

## Next slices

1. **SE-001b** Tuner reads and writes the memory (scope: model + task type); held-out results
   stored, kept out of the digest.
2. **SE-002** Problems mined from real task history (failed tasks, risk flags, unreadable calls,
   compactions, denials) as evidence linked to hypotheses (`improvement_evidence`).
3. **SE-006** The Improver agent: memory, history, help and feedback read tools; proposal cards.
4. **SE-001c** k candidates per round with a selector that screens against refuted attempts;
   memory consolidation into short lessons, reviewed by the user; Improve ▸ Memory view.
5. **SE-003** Adapter-serving spike: one base, attach and switch a LoRA per generation (mlx-swift-lm
   and llama-server), prompt-cache keys include the adapter. Agents get an optional adapter.
6. **SE-004** Trace dataset: verified successes plus memory labels (built 1 Dec, above).
7. **SE-005** LoRA SFT spike in MLX Swift (no second environment manager). RL much later.
