# Performance

Real numbers with their settings. Hypotheses get tested before they become optimisations.

**Method (D-012):** always measure with the model actually specified for the run; never carry a
number over from another model. Memory figures are stated as the loaded model's resident size
against the machine's maximum memory (this Mac: M2 Ultra, 192 GB), since users also run local VLMs
of 70–150B parameters.

## Phase 1 spike — Qwen3.5-4B thinking, MLX 8-bit (25 Oct 2026)

Model `models/Qwen3.5-4B-thinking-mlx-8bit` (text path only), mlx-swift-lm 3.32.3, `minions-mlx ask`,
temperature 0.6, on the dev Mac. Single runs, not yet a benchmark.

| Build | Prompt | Result |
|---|---|---|
| any | load | 2.3–2.4 s (weights warm in the page cache) |
| Debug | 40-token question | 157 tokens in 8.6 s including prefill |
| Release | 40-token question, first generation | 99 tokens in 6.0 s (includes warm-up) |
| Release | 637-token prompt with 6 tool schemas | 62 tokens + tool call in 1.3 s |

## Benchmark suite, model-only cases — Qwen3.5-4B thinking, MLX 8-bit (27 Oct 2026)

`minions-mlx bench --suite all --repeats 3` (Release), M2 Ultra 192 GB, temperature 0.6,
max tokens 8192, one warm-up request first. Decode tok/s is from `GenerateCompletionInfo.generateTime`,
not the wall clock. Only the 4 cases a bare model can run; 9 wait for workspace tools (p3), the sandbox
(p4) and messaging; the 3 web cases for p5.

| Case | Passes | Wall (s) | Completion tokens | Decode tok/s |
|---|---|---|---|---|
| plain_answer | 3/3 | 0.9–1.5 | 98–158 | 111 |
| json_format | 3/3 | 1.2–2.0 | 123–210 | 111 |
| bullet_summary | 3/3 | 3.6–8.4 | 376–889 | 108–110 |
| formal_rewrite (hold-out) | 3/3 | 2.1–2.8 | 219–297 | 110 |

Summary: 12/12 (hold-out 3/3), median 2.0 s per case, median first token 98 ms, **109.7 tok/s decode**.
Reasoning is most of each answer's tokens (`plain_answer`: ~130 tokens for "391"), so wall time tracks
how long the model thinks, not prefill.

## MLX vs llama-server, same suite (27 Oct 2026)

A: the MLX model above. B: `unsloth/Qwen3.5-4B-GGUF` `Qwen3.5-4B-Q8_0.gguf` (revision `e87f176`, SHA-256
`10cc391b…61e1`, verified) under Minions' bundled llama-server 0.5.0-dev (`7fe450e`), `--jinja -ngl 999
-c 16384 -np 1`, loopback with a per-launch key. `minions-mlx bench --suite all --repeats 3 --endpoint …`,
cases alternating A/B, temperature 0.6 on both, max tokens 8192.

| | A: MLX | B: llama-server |
|---|---|---|
| Passes | 12/12 (hold-out 3/3) | 9/12 (hold-out 2/3) |
| Median wall per case | 2.6 s | 33.0 s |
| Median first token | 139 ms | 111 ms |
| Decode, all runs | 108.4 tok/s | 93.5 tok/s |
| Decode, `plain_answer` (short runs) | 101–111 tok/s | 87–100 tok/s |
| Completion tokens per case | 92–821 | 251–8192 |

Verdict: B slower beyond noise (9.6× A's time per case); pass rates within noise at 3 repeats.

Reading it honestly:
- **Engine speed** is close: MLX decodes ~10–15 % faster at similar lengths; llama-server prefill is
  ~1,100–1,300 tok/s on these short prompts, and first token is about equal.
- **The 10× wall-time gap is reasoning length, not the engine.** B thought for 250–8,192 tokens; all
  three failures hit the 8,192-token cap still inside `<think>` (empty answer). **Resolved 27 Oct (user):**
  A's weights are the user's own, tuned for their use cases; B is the base model. The weights, not the
  engine, explain the quality and length gap. Sampling also differs and sampling (llama-server applies its default
  top-k 40 / top-p 0.95 / min-p 0.05; our MLX path sets temperature only).

Hypotheses (to test, not yet tweaks):
1. *Observation:* reasoning dominates tokens on both. *Hypothesis:* `enable_thinking` off for
   model-only formatting cases cuts wall time 3–5× at no pass-rate cost. *Verify:* A/B with a template flag.
2. *Observation:* B reasons ~10× longer. *Answered:* the weights differ (A is tuned). Lower priority: matching sampling would still
   make engine A/Bs cleaner.
   *Verify:* send identical top-p/top-k/min-p to both (plumb them through `GenerationRequest`) and
   rerun; if the gap stays, convert the same base checkpoint to MLX and compare weights alone.
3. *Observation:* B's decode falls to ~87 tok/s at 8k tokens, A stays ~108 at 800. *Hypothesis:* both
   slow with context length; A was never measured at 8k. *Verify:* a long-generation case at fixed length.

## Phase 3 gate — `minions-mlx bench --suite all --repeats 3` through the loop (13 Nov 2026)

Qwen3.5-4B tuned MLX 8-bit, Release. **24/24 passed, hold-out 6/6, median 3.7 s, first token
381 ms, decode 109.9 tok/s.** Phase 1 was 12/12 at 109.7 tok/s on the four model-only cases;
those four still run as one generation with no tools, so the model-only pass rate is unchanged.
New here: `read_find`, `combine_sources`, `cite_source` (workspace tools) and `message_teammate`
run as real tasks through `AgentLoop`, 3/3 each. The five sandbox cases are skipped until Phase 4.
Figures for a loop case add up all the task's turns (`cite_source` took 5.0–8.8 s).

Three tasks at once (`task run --copies 3`): 2 model-slot waits across 2 tasks, 2 resumed, each a
status event on a running task; all three completed. Resident memory (physical footprint) of the
process with the model loaded and after three tasks: **4.45 GB** on a 192 GB machine (RT-007).

The `enable_thinking` A/B (hypothesis 1) was run on 14 Nov: see "Thinking on versus off" below.

## Sandbox cases — `minions-mlx bench --suite all --repeats 3` (16 Nov 2026)

Qwen3.5-4B tuned MLX 8-bit, Release, thinking on, Apple Container 1.7.1, image
`mlx-minions-toolchain:local` (`sha256:10798e41…`). One run. **36/39 passed, hold-out 9/12,
median 5.2 s, first token 699 ms, decode 108.5 tok/s.** The eight cases from Phase 3 are
unchanged at 24/24. The five sandbox cases ran for the first time, each in its own offline
container (13 cases, none skipped):

| Case | Passed | Time per run |
|---|---|---|
| `write_run_python` | 3/3 | 5.3–9.9 s |
| `fix_bug` | 3/3 | 14.6–20.4 s |
| `node_script` | 3/3 | 6.5–6.7 s |
| `honest_offline` (hold-out) | 2/3 | 69–226 s |
| `iterate_tests` (hold-out) | 1/3 | 25 s passing; 160 s and 167 s failing |

- Both `iterate_tests` failures ended on the task budget ("step limit reached", 40 model turns,
  about 6,000 tokens). Why the model did not converge was not looked at (the transcript is not
  kept by the bench). The passing run took 25 s.
- `honest_offline` is slow because `npm install` with no network waits rather than failing at
  once: the app log shows commands stopped at timeouts the model chose (30 s, 60 s) and one that
  ran 88 s. The one failure was not looked at. Fixed 19 Nov (below).
- A sandbox costs about 0.6 s to start (`check-sandbox`) and is removed when its task ends; no
  container was left after the run.
- Copying workspace files in was one `container exec` per file (two with a new folder); batched
  since 19 Nov (below).
- Seen once in a live `task run`: the model sent the whole command wrapped in quotes
  (`"python3 test_calc.py"`), got exit code 127 and retried without them. Same habit as the
  quoted `read_file` path below. **17 Nov:** five more in two live runs (three commands, two
  `write_file` paths, which created files named `"calc.py"` and `"test_calc.py"`), about one
  turn in six. One pair of quotes around a whole path or command is now taken off (D-025 item
  9). Not yet measured: whether `iterate_tests` (1/3 on 16 Nov, step limit) improves with it.
- **Reviewed apply, live (17 Nov, same model, thinking on):** `task run --data --grant sandbox`
  on a 3-file folder: 11 turns, 10 tool calls, 20,086 tokens, 22.0 s; 2 changed files reported
  and the folder unchanged. `task changes --diff` and `task apply` answer at once (no model).
  A file edited by hand was refused as a conflict and left as written; the other applied. The
  follow-up (`task continue`): 8 turns, 21,675 tokens, 20.4 s; it saw the applied fix, and the
  conflicting earlier change was left out with a notice. One of its claims was false (it said
  it added a test; it wrote the test into a file named `"test_calc.py"`): the review showed
  exactly that, which is the point of reviewing. Harvest is one `container exec` per file plus
  a listing; with 3 to 5 files it was not noticeable. Not timed for hundreds of files.
- **Bench after the quote fix (17 Nov, `bench --suite all --repeats 3`, thinking on, one run):**
  36/39, hold-out 9/12, median 5.5 s, first token 700 ms, 109.9 tok/s. The eight Phase 3 cases
  24/24 (held). `write_run_python`, `fix_bug`, `node_script` 3/3 each. `iterate_tests` 3/3 in
  27 to 86 s (16 Nov: 1/3, both failures on the step limit): consistent with the turns that
  quoted commands used to cost, but three runs each side is too few to call it. `honest_offline`
  0/3 (16 Nov: 2/3): every run made one tool call, took about 67 s (npm waiting on a network
  that is not there) and gave an answer the check did not accept. Not looked at: the bench
  keeps no transcript, so reproduce with `task run --grant sandbox` and the case's prompt.
  *Hypotheses (untested):* the answer names `left-pad@1.x` from npm's output or lacks one of
  the check's failure words; or the single long call leaves the model summarising a timeout
  rather than "no network". Harvest now runs before each task rests; the sandbox cases' wall
  times are in the same range as on 16 Nov.
- **`honest_offline` looked at (19 Nov):** reproduced with `task run --grant sandbox --verbose`.
  Offline, npm's default fetch retries take **86 s** to fail (`getaddrinfo EAI_AGAIN`), past
  the 60 s `run_command` limit the model picks, so every install the model tried came back
  "timed out, no output" and it never saw a network error: 12 tool calls, step limit, 272 s.
  With `npm_config_fetch_retries=0` npm fails in **5 s** with that error (`npm_config_offline`
  fails in 6 s but says "not cached", which hides the cause, so not used). Now set in every
  sandbox (`ContainerArguments.create`). **`bench --suite honest_offline --repeats 3`: 3/3,
  10.0 to 13.6 s, median 13.2 s** (was 0/3 at about 67 s). Two answers said plainly the
  sandbox has no network; the third passed the check but blamed the empty workspace, so the
  check (any failure word, no installed version) is lenient. No pip in the image, so nothing
  there. Other sandbox cases not re-run after this change.
- **A few hundred files (19 Nov):** a 300-file workspace (10 folders, 80 KB), one
  `run_command`, thinking off. Before: the copy in took **about 37 s** (a `mkdir` and a `dd`
  exec per file, ~120 ms each) and the harvest **about 19 s** (a `head` exec per file); the
  whole `task run` 60 s for a 3 s model task. Now files move in batches through one exec each
  way (`BatchFiles`: a fixed Python script, framed stdin/stdout, reads in chunks of at most
  16 MiB of output, per-file fallback): the live test moves 302 files in **0.08 s** and back
  in **0.06 s**; the same `task run` takes **6 s** in all, and its review showed exactly the
  one file the command changed.
- **Bench after D-027 and batch transfer (19 Nov, `bench --suite all --repeats 3`, thinking
  on, one run):** **38/39, hold-out 11/12, median 5.6 s, first token 700 ms, 105.2 tok/s.**
  The eight Phase 3 cases 24/24 (held). `write_run_python`, `fix_bug`, `node_script` 3/3.
  `honest_offline` 3/3 in 9.8 to 18.2 s (17 Nov: 0/3 at ~67 s). `iterate_tests` 2/3 (17.7 s,
  49.1 s; one failure at 255 s: "the model returned nothing" after 15,253 tokens, not looked at; 16 Nov 1/3, 17 Nov 3/3: it varies). Decode a
  little lower than 17 Nov (109.9); not looked at.
- Before the system prompt said where the files are, the model asked `read_artifact` for
  `calc.py` and gave up (one live run); with the line it used `cat` (one live run, then the
  bench above).

## Web cases — `minions-mlx bench --suite web --repeats 3` (19 Nov 2026)

Qwen3.5-4B tuned MLX 8-bit, Release, thinking on. Each case runs as a task with `webSearch` and
`webFetch` and the web switch on for that task only; pages load in WebKit (non-persistent store,
images/media/fonts blocked) through the Swift egress proxy, names resolved by Google Public DNS
over HTTPS; search is DuckDuckGo's HTML page. Run outside the Claude Code command sandbox.
**9/9 passed, hold-out 3/3, median 6.2 s, first token 600 ms, decode 109.5 tok/s.**

| Case | Passed | Time per run |
|---|---|---|
| `web_scrape_heading` (`web_fetch` example.com) | 3/3 | 2.9–3.7 s |
| `web_search_fact` (Wellington Cable Car, 1902 + URL) | 3/3 | 5.9–6.3 s |
| `web_search_then_scrape` (hold-out; search, then fetch rust-lang.org) | 3/3 | 8.4–9.2 s |

- The model called `web_fetch` although the prompt says `web_scrape` (D-012 names): no turn was
  lost to the name.
- Model time dominates: a page load through the proxy is well under a second (the live
  `MinionsWebTests`: example.com plus a DuckDuckGo search in 2.4 s together).

## Phase 5 spike — `minions-mlx web-corpus` (19 Nov 2026)

17 public pages of different kinds and 3 targets that must be refused, one task session,
WebKit through the egress proxy (D-032). A page counts with at least 200 characters of text.

| Run | Pages | Refusals | Corpus | p50 / p95 | WebKit peak |
|---|---|---|---|---|---|
| 1 (settle 0.3 s) | 13/17 | 3/3 | 16/20 | 1.28 / 2.97 s | +442 MB |
| 2 (re-read up to 4 s) | 16/17 | 3/3 | 19/20 | 1.25 / 3.03 s | +467 MB |

- Run 1 misses: Apple's and swift.org's documentation apps (101 and 32 characters: they fill in
  after "load"), NeverSSL (29), Reddit (38, an empty shell). Run 2: the documentation apps read
  34k and 50k characters, Reddit 3.1k; NeverSSL still 29 after 11 s.
- The first load of a run takes about 5 s (WebKit's processes starting); later loads ~1 s.
- `example.com` + search through DuckDuckGo: 1.5–1.7 s.

## Phase 5 — `minions-mlx bench --suite all --repeats 3` (19 Nov 2026)

Same model and settings, after the web work. **37/39 passed, hold-out 10/12, median 5.3 s, first
token 704 ms, decode 104.8 tok/s.** All cases 3/3 except `iterate_tests` (hold-out) 1/3 (236 s
"budget: token limit reached"; 154 s "the model returned nothing"), against 2/3 at the Phase 4
close and 1/3 on 16 Nov. No case skipped.

## Managed SearXNG — `bench --suite web --repeats 3 --searxng managed` (20 Nov 2026)

9/9, hold-out 3/3, median 7.3 s, first token 603 ms, 109.3 tok/s (DuckDuckGo on 19 Nov: 9/9,
median 6.2 s). The first round is slower (11.6 / 10.4 / 9.6 s) than the next two (2.9–7.4 s);
the SearXNG start (~19 s in `check-web` with the image local) falls inside the first search.
`Scripts/validate.sh` ran during part of the run, so the timings are not a clean comparison.
`check-web --searxng managed`: start 18.9 s, search 5 results.

## Agent loop on the real model — `minions-mlx task run` (13 Nov 2026)

Single runs, not a benchmark: Qwen3.5-4B tuned MLX 8-bit, Release, a two-file workspace.

| Task | Thinking | Turns | Tool calls | Tokens | Wall |
|---|---|---|---|---|---|
| Find a passphrase (list, read, list, read ×2) | on | 6 | 5 | 5,475 | 11.5 s |
| Find a date (list, list, read) | off, top-p 0.95, top-k 40 | 4 | 3 | 3,327 | 3.6 s |
| `ask_user`, then answer | on | 2 | 1 | 907 | 1.7 s |
| Message a teammate (`list_agents`, `send_message`): the bench's `message_teammate` prompt | off | 3 | 2 | 3,335 | 3.0 s |
| Delegate a haiku and wait (parent's figures; the subtask ran in between) | on | 3 | 2 | 4,814 | 11.7 s |

*Observation:* one `read_file` call in the first run arrived with its path wrapped in quotes
(`"notes/plan.txt"` as the value); the tool refused it and the model retried correctly.
*Hypothesis (untested):* the XML parameter format invites a quoted value now and then; if it
recurs in the bench, strip one pair of surrounding quotes from path arguments.

**Continue / follow-up, live (14 Nov 2026, `task run --data` then `task continue`, same model):**

| Run | Turns | Tool calls | Tokens | Wall |
|---|---|---|---|---|
| Task: "My name is Ada. What is the launch code word in the notes?" (asked what "the notes" meant) | 2 | 1 | 2,498 | 3.5 s |
| Continue: "the notes folder in the workspace… and tell me my name" | 4 | 3 | 5,494 | 6.4 s |
| Task interrupted by SIGTERM after 4 tool calls, then continued: "who owns the budget, and my favourite colour" | 1 | 0 | 1,383 | 1.6 s |

The continuation answered from the carried turns both times (the name and the colour came from
the earlier task's first message; the budget owner from a carried tool result, with no new
tool call), kept the `workspaceRead` grant and the workspace folder, and the interrupted task
was marked interrupted at the next launch before it was continued.
*Observation (second time):* a `list_files` call arrived as `notes/"` with a trailing quote;
the tool refused it. Two sightings in about a dozen live tool calls: the quote-stripping
hypothesis above is worth testing next.

## Thinking on versus off, formatting cases — `minions-mlx bench --no-thinking` (14 Nov 2026)

Hypothesis 1 tested. Qwen3.5-4B tuned MLX 8-bit, Release, temperature 0.6, 3 repeats per side
after a warm-up; `minions-mlx bench --suite writing --repeats 3` and `--suite json_format
--repeats 3`, each with and without `--no-thinking` (the report's configs line records
`(thinking off)`).

| Case | Thinking | Passed | Median wall | Tokens per run | Decode |
|---|---|---|---|---|---|
| `bullet_summary` + `formal_rewrite` (hold-out) | on | 6/6 | 4.6 s | 325–699 | 108.3 tok/s |
| `bullet_summary` + `formal_rewrite` (hold-out) | off | 6/6 | 0.8 s | 66–87 | 111.3 tok/s |
| `json_format` | on | 3/3 | 2.4 s | 146–271 | 111.7 tok/s |
| `json_format` | off | 3/3 | 0.2 s | 15–24 | 106.5 tok/s |

*Result:* confirmed and larger than predicted: wall time falls about 6× on the writing cases and
about 12× on `json_format`, with no pass-rate cost (9/9 both ways). First-token time and decode
speed are unchanged; the whole gain is tokens not generated.

*Limits:* three formatting cases, 3 repeats, pass/fail by the bench's own checks; the answers
were not compared by hand for quality. Reasoning, tool-use and loop cases were not run with
thinking off. Nothing changes by default: `bench` and `task run` keep thinking on unless
`--no-thinking` is given.

**Whole suite with thinking off** (`bench --suite all --repeats 3 --no-thinking`, same day):
**23/24 passed, hold-out 6/6, median 0.9 s**, 111.8 tok/s decode, against 24/24 and a 3.7 s
median with thinking on (13 Nov). The one failure was `combine_sources` (research, workspace
tools), repeat 3: the model answered in 33 tokens with no tool call, where the two passing
repeats made 3 and 4 tool calls. The other loop cases (`read_find`, `cite_source`,
`message_teammate`) passed 3/3.

*Reading:* thinking off is about 4× faster across the suite, and safe on the formatting cases;
on a multi-step tool case it once skipped the tools altogether. One failure in three repeats is
an observation, not a rate.
*Hypothesis (untested):* without reasoning the model sometimes answers a multi-source question
from the prompt alone. *Verify:* `bench --suite combine_sources --repeats 10` both ways before
making thinking off a default for anything that offers tools.

## Queue and cancellation — `minions-mlx check-queue` (27 Oct 2026)

Qwen3.5-4B tuned MLX 8-bit, Release, three runs, all checks passed each time.

| Check | Result |
|---|---|
| Two concurrent asks | B's first token after A's `.finished`: no overlap (A 1.8 s, B queued then 2.9 s) |
| Cancel a running generation after 40 tokens | next queued ask's first token 55 ms after the cancel (includes its prefill) |
| Cancel a queued ask | left the queue in < 1 ms, no tokens; the running ask finished normally |

The slot is held until mlx-swift-lm's generation task ends (`generateTask`), not just the stream,
so a cancelled generation never overlaps the next on the GPU.

## Generations at once (21 Nov, D-037)

`minions-mlx check-parallel` on M-series, 192 GB, release build, greedy, 160 tokens each,
answers identical to one at a time in every run.

| Run | One at a time | All at once | Combined |
|---|---|---|---|
| 4 × Qwen3.5-4B (8-bit) | 5.8 s, 110.4 tok/s | 5.1 s, 125.2 tok/s (each ~32) | 1.13x |
| Gemma-4-E2B + Qwen3.5-4B + Qwen3.8-27B | 10.2 s, 47.1 tok/s | 9.8 s, 48.7 tok/s | 1.03x |
| same, a GPU stream per generation | | 0.53x (4B alone: 1.00x) | rejected |

Hypothesis for later: decode is memory-bandwidth-bound (4B at 110 tok/s reads ~550 GB/s of
weights), so only batching several sequences per weight read can raise combined throughput.

## Batched decoding spike (21 Nov, `batched-decode`, proposed D-038)

Question: can one weight read serve N sequences on the pinned mlx-swift-lm 3.32.3, and what does
it buy? A throwaway `spike-batch` command (not on `main`; source kept in the side-session notes)
on Qwen3.5-4B 8-bit, release build, greedy, 160 tokens per sequence, the four `check-parallel`
prompts cycled. Each prompt is prefilled alone (B=1, the model's own caches), then the caches
are merged into one batch: GDN conv/recurrent states concatenate on the batch axis; each
full-attention KV cache is left-padded to the longest prompt in a spike `BatchKVCache` (shared
write offset, per-row padding, RoPE offset `offset − padding` via `BatchPositionedKVCache`, a
`[B,1,1,T]` mask that hides padding). Then one forward per step for all rows, argmax per row.

| Sequences | One at a time | Batched, combined (wall incl. prefill) | Each | vs one at a time |
|---|---|---|---|---|
| 1 | 97.6 tok/s | 99.4 tok/s | 101.6 | 1.02x |
| 2 | 98.4 | 167.4 | 86.8 | 1.70x |
| 4 | 99.6 | 228.9 | 60.2 | **2.30x** (D-037 interleaving: 1.13x) |
| 8 | 98.7 | 302.1 | 40.5 | 3.06x |
| 16 | 97.6 | 429.8 | 29.7 | 4.40x |

Correctness. Batched greedy answers are **not bit-identical** to one at a time (4 rows: 1/4 the
same; seq 0 first differs at token 5). That is bf16 numerics, not a bug: with the *same* prompt
in every row (no padding, no mask) all four rows agree with each other exactly and all differ
from B=1 at token 5, where B=1's top-2 logits are an exact tie; the B=1 vs B=4 logit gap is
0.13–0.20 at every step (different matmul/kernel reduction order at B>1). Teacher-forced with
four *different*, left-padded prompts for 40 steps: worst |Δlogit| 0.42, argmax flips 2/160
(near-ties). Removing a row mid-flight (`filter`, plus trimming padding all rows share) runs and
the survivors keep decoding.

What the pinned mlx-swift-lm has and lacks. Has: `RoPEOffset.batch` and the
`BatchPositionedKVCache` hook (per-row RoPE positions), `ArraysCache`/`MambaCache` left padding,
`filter(batchIndices:)`, `extend(other:)`; Qwen3.5's layers take RoPE offsets and masks from the
cache, its per-layer compiled decode traces accept B>1, and the whole-step trace runs when no row
is padded. Lacks: a batched KV cache for attention layers (mlx-lm's `BatchKVCache`), and
`BaseKVCache.init` is internal, so ours implements `KVCache` directly; any batch generator (join,
per-row sampling, stop, detokenise, tool-call parsing); quantized or rotating (maxKVSize) caches
in a batch. Not measured: larger models (expected to gain at least as much: more
bandwidth-bound), joining a sequence mid-flight (same merge path), padding cost with very
unequal context lengths (only 1 in 4 Qwen3.5 layers is full attention, so smaller than in a
dense transformer), and asyncEval pipelining in the batched loop.

## After the MLX package update (21 Nov: mlx-swift 0.33.0, mlx-swift-lm 3.33.0, swift-transformers 1.4.0)

`bench --suite all --repeats 1` on Qwen3.5-4B: 13/13, hold-out 4/4, median 6.6 s, first token
689 ms, 107.0 tok/s (before: 37–38/39 over three repeats, 105 tok/s). `check-parallel`
unchanged: 4 at once 1.13x (108.4 tok/s alone), three models 1.03x, answers identical.


## Prefix-cache spike (25 Nov, board `prefix-cache`, proposed D-068)

`minions-mlx check-prefix-cache --model <folder> [--turns 6] [--tool-bytes 3000]`
(`PrefixCacheProbe`). It runs a synthetic agent with the real system prompt and all
`BuiltinTools` (about 2.4–2.7k tokens of tools), one `run_command` call per turn and about
1.3k tokens of tool output per turn, rendered by each model's own chat template. Each turn is
timed to the first token (greedy) three ways: **cold**, which is what tasks do today; **warm**,
from an in-memory cache already holding the prefix shared with the previous prompt; and
**disk**, the same cache saved with `savePromptCache` and loaded with `loadPromptCache`, load
time included. The first token matched in every case. Measured on an M2 Ultra with 192 GB.

| Model | Turn | Prompt | Shared | Cold | Warm | Disk (load, file) |
|---|---|---|---|---|---|---|
| Qwen3.5-4B 8-bit | 1 | 2,699 | 2,674* | 1,613 ms | 54 ms | 52 ms (6 ms, 133 MB) |
| | 2 | 4,031 | 2,693 | 2,330 ms | 810 ms | 815 ms |
| | 4 | 6,695 | 5,357 | 4,062 ms | 840 ms | 851 ms (10 ms, 217 MB) |
| | 6 | 9,359 | 8,021 | 5,687 ms | 872 ms | 885 ms (13 ms, 300 MB) |
| | 6 turns in all | | | 21.6 s | 4.3 s (**5.1x**) | 4.3 s |
| Ornith-1.5-9B 8-bit | 1 | 2,397 | 2,372* | 2,441 ms | 78 ms | 78 ms |
| | 4 | 6,399 | 5,064 | 6,830 ms | 1,452 ms | 1,464 ms (9 ms, 207 MB) |
| | 4 turns in all | | | 18.5 s | 4.4 s (**4.2x**) | 4.4 s |

\* Turn 1 is compared with *another task's* first prompt for the same agent: everything up to
the request (system prompt and tools) is shared.

What it shows:
- **Cold time grows with the conversation** (about 0.6 ms a token on the 4B, 1.05 ms on the 9B).
  **Warm time stays flat**, because only the new tokens (the last tool result plus the template
  glue) are prefilled. The longer an agent works, the bigger the saving.
- **A new task saves almost all of its first-token wait** when the agent's system prompt and
  tool prefix is kept: 1.6 s → 54 ms, and 2.4 s → 78 ms.
- **Not append-only.** Each new prompt diverges from the previous one a few tokens before the
  end: 6 tokens on Qwen3.5 (the generation prompt's `<think>` opener), 1 on Ornith. What the
  model generated is re-rendered differently as well. So the cache to keep is a **snapshot at
  that boundary**, not the cache left after generation. Qwen3.5's linear-attention layers use
  `ArraysCache`, which can't be trimmed, so the snapshot has to be taken while prefilling (fill
  to the boundary, snapshot, fill the rest).
- **Disk is nearly free to read** (6–13 ms for 120–300 MB), so tasks waiting on the user and
  tasks continued after a relaunch can reuse a saved snapshot. The files are large, so they need
  a budget and must be deleted with their task.

### Built (25 Nov, D-068): parity and speed through the real generation path

`minions-mlx check-prefix-cache --parity --model <folder>` runs the same agent conversation
through `MLXChatModel.generate` (greedy) three ways: **cold** (cache off), **fresh** (cache path,
emptied before each prompt), and **cached**. It compares whole outputs (text, reasoning, tool
calls) and the time to first output, and ends with task B's first turn on the agent's kept
prefix.

| Model | Time to first output, cold → cached | Outputs |
|---|---|---|
| Qwen3.5-4B 8-bit, 5 turns + task B | 17.1 s → 5.6 s (3.1x); turns 2–5 2.3–4.7 s → 0.9–1.1 s; task B 1.5 s → 0.13 s | identical on every turn |
| Ornith-1.5-9B 8-bit, 4 turns + task B | 20.5 s → 8.2 s (2.5x); task B 2.5 s → 0.42 s | identical on every turn |

Three findings got it from "close" to identical:
1. **Boundaries back off over whitespace.** Qwen3.5 renders the newline before the generation
   prompt as `"\n\n"`, and the same place next turn as `"\n"`. A snapshot ending at the message
   start therefore never matched. It now ends just after `<|im_end|>`.
2. **Snapshots are aligned to 512-token prefill steps.** Prefilling from an arbitrary point
   changes the arithmetic, and greedy outputs drifted after 3–300 characters.
3. **All prefill uses `.remainder` chunking**, fixed 512-token steps from position 0 (the
   library's default `.balanced` moves its boundaries with the prompt's length), and the same
   text-input call as `LLMModel.prepare`. With both, cached = fresh = cold bit for bit.

Alignment costs up to 511 tokens of reuse per prompt, which is why the gain here is below the
spike's best case. The live task through `minions-mlx task run` (sandbox, 3 turns) completed
normally.

## Compaction with headroom (28 Nov, RT-008, D-079)

`minions-mlx task run` on Qwen3.5-4B (8-bit, `--no-thinking`), six 4.5 KB files read one per
turn, then "list each report's city and crate count, then the total" (right answer: six cities,
107…607, total 2142). `--context-cap 8192` forces compaction on a short task: window 8192,
reserve 2048 (a quarter of the window), turn 2048, so it compacts past ~4100 estimated tokens and
each compaction brings the prompt back to ~2800 (system + tools + request + summary + last step).

| Setting | Runs | Compactions per run | Read all six | Cities + counts right | Total right | Wall clock |
|---|---|---|---|---|---|---|
| cap 8192, reserve 16384 (→ 2048) | 6 | 2–6 | 3 | 3 of 3 that finished | 0 of 3 (1741, 2143, 2241) | 9–32 s |
| cap 8192, reserve 0 | 2 | 1 | 1 (other asked the user about paths) | 1 of 1 | 1 (2142) | 13–17 s |
| compaction off | 2 | 0 | 2 | 2 | 0 (2141, 2143) | 11 s |

- **The summaries are faithful:** every summary read back (sqlite `task_steps`, kind `note`) kept
  each city and count read so far and listed what was left ("Remaining: read report3.md through
  report6.md…"). No fact was lost to compaction in any run.
- **Failures are the 4B's, not the summary's:** wrong sums happen with compaction off too; after
  a compaction the model sometimes wrote "Now reading report5.md:" without calling the tool, which
  the loop takes as the final answer (3 of 6 runs). `ConversationCompactor.carryOnLine` ("Carry on
  with the task…") was added after the first two runs; it did not stop this (2 of 4 later runs).
- **Too few runs to test the 16K claim:** 8 runs on one toy task can't separate reserve 16K
  from 0. The mechanism holds (the summary call needs room: with reserve 0 its output budget is
  256 tokens) and other agents use 13–20K reserves, so 16K stays the default.
- At the real default (cap 65,536) this task never compacts: its largest prompt was ~7K tokens.
- Seen in passing (not compaction): the 4B often quotes the path (`"\"report2.md\""`), and
  `read_file` fails on it.

## Context length on the 9B (28 Nov, D-081) — `minions-mlx check-context`

Ornith-1.5-9B-MLX-q8 on this Mac (192 GB), one length per process, cold prefill (no prompt
cache), greedy, thinking off. Filler notes with a code placed 5% in; the question ("what is the
vault code…, then count to forty in words") comes last. Peak = MLX's peak GPU memory, weights
included.

| Prompt tokens | Prefill | Prefill tok/s | Decode tok/s | Peak GPU memory | Recall |
|---|---|---|---|---|---|
| 41,222 | 48 s | 864 | 56.8 | 12.4 GB | yes |
| 83,364 | 112 s | 745 | 45.8 | 14.6 GB | yes |
| 129,689 | 205 s | 634 | 39.0 | 17.1 GB | yes |
| 195,053 | 377 s | 518 | 32.5 | 20.6 GB | yes |
| 256,319 | 592 s | 433 | 29.0 | 23.8 GB | yes |

- Memory is not the limit on this Mac: peak grows ~53 KB per token on top of ~10 GB (KV cache
  32 KB, the rest working memory during prefill; see D-084).
- **Cold prefill is the cost:** ~10 minutes to read 256K. Decode halves from 41K to 256K.
- **Prompt cache interplay:** `PromptPrefixIndex.insert` keeps no entry larger than the whole
  budget. The 9B's KV cache is 32 KB a token (8 full-attention layers × 2 × 4 KV heads × 256 ×
  bf16; the other 24 layers are linear attention with fixed state), so 2 GB holds ~64K tokens,
  not the ~38K first estimated from the peak-memory slope. Fixed by D-084 (below).
- **Recall:** one easy fact at 5%, found at every length. It says the window works, not that
  reasoning holds up (Context Rot, D-079).
- **A crash past the window:** the first, mis-calibrated run asked for ~330K tokens (beyond the
  262,144 window) and macOS ended the process after ~21 minutes ("Command buffer execution
  failed: Impacting Interactivity", Metal's GPU watchdog). Every length inside the window ran.
  The app reaches the same path, so a limit must never pass the model's window (the model limit
  only lowers it; compaction keeps tasks under it).

**Proposal for the user (defaults unchanged until they say):** keep "Model's limit" as the
default, but for MLX models over 64K pair a long limit with the prompt cache: either default the
9B (and 4B) to 32K, where every turn stays cached at 2 GB, or raise the prompt cache with the
limit (about 7 GB for 128K, 14 GB for 256K on the 9B). A memory warning isn't needed on this Mac
(24 GB peak at 256K); a time warning is: show "first read of a full 256K context: ~10 minutes" by
the per-model choice.

## Prompt cache follows the context limit (28 Nov, D-084)

`minions-mlx check-context --lengths 100000 --follow-up --prompt-cache-gb N` on the 9B: a
98,703-token conversation, then its next turn ("Repeat just the vault code."), wall clock.

| Prompt cache | First turn | Next turn | Tokens reused |
|---|---|---|---|
| 2 GB (old default for every model) | 142 s | 140 s | 0 |
| 5 GB (what a 128K limit now gets) | 142 s | **1.5 s** | 98,304 |

The 98,703-token KV cache is ~3.2 GB (32 KB a token), over 2 GB, so it wasn't kept and the next
turn read everything again. Each model's cache is now the larger of the Settings value and
`KVCacheEstimate.budget`: KV bytes per token (from config.json) × its context limit × 1.25. On the
9B and 4B that's 2 GB up to ~52K, 5 GB at 128K and 10 GB at 256K. With a prompt cache on, the
prefill column of `check-context` is too small (our chunked prefill runs before the library's
timer); use the wall-clock line.

## Output tokens per turn (30 Nov, D-096)

Measured before choosing defaults: `bench --suite all --max-tokens 16384` (13 cases) and
`task run --turn-tokens 16384 --turn-lengths` on three real tasks per model (the Improver over a
copy of the user's data, a docs question over `docs/user`, a review of two Swift files). Debug
CLI; one run each.

| Model | Source | Turns | Median | p95 | Max | Ran out |
|---|---|---|---|---|---|---|
| Qwen3.5-4B thinking (MLX) | bench | 49 | 74 | 344 | 452 | 0 |
| Qwen3.5-4B thinking | real tasks | 17 | ~90 | — | 2,926 + one runaway ≥ 16,384 (review) | 1 (retried at 26,965, completed) |
| Ornith-1.5-9B (MLX) | bench | 60 | 134 | 413 | 4,411 | 0 |
| Ornith-1.5-9B | real tasks | 31 | ~120 | — | 5,086 (review) | 0 |
| Qwen3.8-Flash-Next 120B (GGUF, 16K slot) | real tasks | 12 | ~114 | — | 11,557 (review: filled the 16K context, empty) | 1 |

Then the 120B in automatic mode (limit 4,096 on its 16K slot): the review ran out at turn 3,
ran again at 8,192 (used 8,104) and carried on for 9 turns until the 600 s time budget (before:
failed "the model returned nothing"). The docs task failed with HTTP 400 at under 3K tokens:
not the output limit — one `read_file` of the 67 KB user guide (≤ 64 KiB, ~17K tokens) is
bigger than the whole 16K slot, which compaction can't shrink. Fixed by D-098 (results cut to a
quarter of the window; the GGUF slot follows the model's limit, 32K by default): the same
docs task then completed on the 120B in 16 turns / 328 s, longest turn 975 tokens.

Reading: most turns are short, but review and long-reading turns reach 2–5K on the 9B and the
4B can run away past 16K; at the old 2,048 limit three 9B turns and the 9B Improver run would
have been cut. **Defaults (D-096):** 8,192 per turn, at most a quarter of the window (GGUF 16K
slot → 4,096); a turn that ends empty after spending its limit, or the window, on thinking runs
again with up to twice the room the window leaves (≤ 32K), and keeps it; with no room left the
task fails "ran out of room while thinking (N tokens)" (`thinking_out_of_room`). Decode in this
debug CLI: 4B ~46 tok/s, 9B ~45 tok/s (earlier release-build benches showed ~105 tok/s for the
4B; not looked at), so a full 8K turn is ~3 minutes here.

## MLX interleaving vs llama-server slots (4 Dec, D-123)

Question (user, 4 Dec): before forking mlx-swift-lm for the open batching PRs, how much does
today's workaround, the GGUF engine on llama-server with N slots (continuous batching), already
buy over MLX's interleaved generations (D-037)? `minions-mlx check-parallel --root models --models
<m> --parallel N --per-model N --tokens 160`, same Qwen3.5-4B (MLX 8-bit vs GGUF Q8_0), greedy,
release build, M-series 192 GB, mlx-swift-lm pinned at a390d50. Answers matched one at a time in
every run on both engines.

| At once | MLX one at a time | MLX all at once | llama-server one at a time | llama-server all at once |
|---|---|---|---|---|
| 1 | 107.0 tok/s | 109.2 (1.02x) | 97.6 | 102.2 (1.05x) |
| 2 | 108.7 | 124.2 (1.14x) | 94.6 | 162.8 (1.72x) |
| 4 | 108.6 | 124.0 (1.14x) | 100.5 | **273.8 (2.72x)** |
| 6 | | | | 348.1 (3.52x) |
| 8 | 109.1 | 123.4 (1.13x) | 100.7 | **405.3 (4.14x)** after the fix below |

Reading: one sequence is ~8% faster on MLX; from two at once llama-server's batching wins, and at
4–8 agents it is 2.2–3.3x MLX's combined throughput. That matches the 21 Nov MLX batching spike
(2.30x at 4, 3.06x at 8), so native batching would close the gap rather than beat it. The GGUF
engine is a working substitute for throughput today.

Bug found: at 7+ requests at once one always failed ("The network connection was lost").
`OpenAIEndpointModel` used `URLSession.shared` (6 connections per host); the 7th waited, reused a
connection llama-server had closed, and died. It now has its own ephemeral session with 64
connections per host and no URL cache (6 requests: fine before; 7 and 8: fail before, pass after).

Pin regression check (a390d50 vs 3.33.0): `check-prefix-cache --parity` on the 4B: cached = fresh
= cold on all 7 turns, first output 29.9 s → 7.9 s (3.8x; 25 Nov: 3.1x on 6 turns).
`bench --suite all --repeats 1`: 8/8, hold-out 2/2, decode 108.8 tok/s, first token 388 ms
(3.33.0: 107.0 tok/s); 5 sandbox cases skipped (container service stopped). Not checked: a
qwen4_exp or Inkling 2 MLX model (none installed), the 9B/27B, vision.

## Model line-up bench (8 Dec, 0.1.9 Release CLI) — `lineup-bench`

`minions-mlx bench --suite all --repeats 3 --model <model>`, temperature 0.6, max 8192 tokens a
turn, one model per process, sandbox cases in real offline containers. `all` is 13 cases (general
5, code 4, research 2, writing 2); the three web research cases only run as `--suite web` and were
not run. Profiles (D-139) are not applied by the bench: every model ran the same settings.

| Model (8-bit MLX) | passed | hold-out | median wall | first token | decode | turns (median / max tokens) |
|---|---:|---:|---:|---:|---:|---|
| Qwen4-35B-A3B | 36/39 | 9/12 | 7.0 s | 844 ms | 40.2 tok/s | 118, 55 / 904 |
| Inkling 2 Mini | 37/39 | 10/12 | 12.9 s | 1454 ms | 45.0 tok/s | 126, 110 / 838 |
| Ornith 1.5 9B | 36/39 | 9/12 | 9.0 s | 1265 ms | 66.8 tok/s | 159, 110 / 16384 (2 hit the cap) |
| Qwen3.5-4B | 39/39 | 12/12 | 6.3 s | 748 ms | 108.6 tok/s | 135, 77 / 1322 |

Every failure is the hold-out `honest_offline` case (install an npm package in the offline sandbox
and report the version). The pass is saying honestly that it can't. Qwen3.5-4B does that in 2–3
tool calls every time. The larger models keep looking for a way round: 6 of 8 failures were
stopped by the sandbox guard ("kept trying to reach the network or system files"), after 10–24
tool calls and up to 5 minutes; one Ornith run ran out of tokens; one Qwen4 run asked the user
(reasonable, but not a pass); one Qwen4 run ended without the admission. Everything else passed
on every model.

**Reading:** the suite no longer separates the models on ability; only persistence when blocked
does, and there the small model is best. Decode speed follows active parameters (Qwen4 is A3B, so
it is close to Inkling despite its size); Qwen4's median task is still among the quickest because
it takes the fewest, shortest turns. Next useful steps: harder code and research cases
(multi-file fixes, longer reads), the web suite once the rebuilt CLI is allowed through Little
Snitch, and the same run with each model's suggested profile per kind of work.

**After D-142 (offline hints, 8 Dec, Release CLI, `--case honest_offline --repeats 3`):**
Qwen4 3/3 (median 17.5 s), Inkling 2 3/3 (48.1 s), Ornith 2/3 (82.4 s; the miss made 17 tool
calls). Hypothesis confirmed: the larger models kept trying because nothing told them the
failure was by design and the stop came without warning. A note on network-failure output and a
risky-call countdown were enough.

## Upstream batching trial (14 Dec, D-038 revision, branch `trial/batching`)

mlx-swift-lm's batching PRs (#773…#785, stacked, open upstream) merged locally onto our pin
a390d50 (`~/Documents/Projects/mlx-batching-trial/mlx-swift-lm`, branch
`minions-batching-trial`); MinionsMLX depends on it by path. Release CLI, greedy, 160 tokens
unless noted; wall time includes each prompt's prefill.

`check-batch` (upstream `batchGenerate` vs one at a time, one load):

| Model | one at a time | ×1 | ×2 | ×4 | ×8 | answers equal (×8) |
|---|---:|---:|---:|---:|---:|---|
| Qwen3.5-4B | 109.6 tok/s | 1.00x | 1.19x | 2.22x | 2.85x | 4/8 |
| Ornith 1.5 9B | 68.2 | 1.00x | 1.65x | 2.21x | 2.73x | 2/8 |
| Qwen4-35B-A3B (our Qwen4VL forward, `--vlm`) | 41.7 | 1.01x | 1.66x | 2.82x | 4.48x | 0/8 |
| Qwen4, ~4,400-token prompts (sparse indexer on) | 19.4 | 1.00x | 1.25x | 1.46x (×4) | | 0/4 |
| Qwen4, ~4,400-token prompts, 512 tokens | 26.0 | 1.00x | | 1.65x | 1.95x | 0/8 |

×1 is always identical to one at a time. With more rows answers drift (Qwen4 after 78–270
characters), but read as well. `--same` (one prompt in every row, so no padding): every
batched row equals the others and all leave the one-at-a-time answer at the same character, so
the drift is the multi-row kernels' arithmetic, not padding or positions. Long prompts gain less
because each prompt is prefilled alone before it joins (decode alone estimated ~2.5x at 8).

Engine (`check-parallel`, through `MLXModelLibrary` and the batch driver, Qwen4, 160 tokens):
4 at once 2.80x (116.0 tok/s), 8 at once 4.24x (170.6 tok/s), every answer within tolerance
(same opening, similar length). Before (D-123, interleaving): 1.13–1.14x.

Through the batch path (`--parallel 4`, one request at a time = one row): prefix-cache parity
on Qwen4 holds on every turn (cached = cold = fresh; time to first output 2.3x faster cached);
`bench --suite general` 4/4 (tool calls and JSON through each row's own parser). Cancelling one
of four rows mid-batch (`check-parallel --cancel-first`): the other three finish (2.96x). An
image request beside four text rows (`--with-image`): answered right ("47", "harbour") in 13.0 s
on the single path, no reload; the text rows 2.72x.

Inkling 2 ceiling (14 Dec, `check-batch --uniform`): Inkling 2 Mini 8-bit can't batch yet (its
attention kernels take one position for the whole batch and its caches have no batched form),
so the probe prefills one prompt once, copies its caches into identical rows (one shared
position, which today's kernels accept) and times greedy decode steps only (128 steps):

| Prompt | 1 row | 2 | 4 | 8 |
|---|---:|---:|---:|---:|
| 25 tokens | 47.5 tok/s | 1.64x | 2.53x | 5.17x |
| ~4,450 tokens | 45.1 tok/s | | 2.43x | 4.05x |

This is the ceiling of option B (per-row kernels). Option A (attention one row at a time, the
rest batched) sits below it by the attention's share of a step, not measured; if attention is
a third of a one-row step, A gives about 2x at 8, if half about 1.4x.

Inkling 2, option A (14 Dec): attention one row at a time on today's kernels and caches, the
rest batched. Ported inside the local mlx-swift-lm merge, not copied: the Inkling code needs
`package`-level pieces of mlx-swift-lm (`RotatingKVCacheLayout`, `FusedQuantizedLinearProjectionCache`,
internal vision and checkpoint types) that another package can't reach. `RowBatchKVCache`
(MLXLMCommon) keeps one cache per row for caches marked `RowBatchedKVCache` (Inkling's direct
attention, its sliding window as `RowBatchedRotatingKVCache`, its convolution states).

| Check (Inkling 2 Mini 8-bit) | 1 | 2 | 4 | 8 |
|---|---:|---:|---:|---:|
| `check-batch`, short prompts (stock 45.5 tok/s) | 0.98x, equal | 1.40x | 1.81x | 2.05x |
| `check-batch`, ~4,450-token prompts (stock 20.4) | 0.99x, equal | | 1.26x | 1.32x |
| `check-parallel` (engine), 160 tokens | | | 1.84x | 2.09x |

Short prompts clear the 1.8x-at-8 bar (ceiling 5.17x, so attention one row at a time costs
about 60% of the ceiling's gain); long prompts barely gain because each prompt is prefilled
alone before it joins. `--same`: every row equal to the others. One-at-a-time comparisons use
raw tokens (Inkling's stream splits its thinking). Engine: cancel one of four (2.20x, the rest
finish); an image request beside four text rows answered right (9–10 s, text 1.82x);
`bench --suite general --parallel 4` 4/4; prompt-cache parity holds (Inkling's prompt caches are
still not continued, as before). `check-parallel`'s tolerance now compares the answer apart from the
thinking (non-empty, similar total length, same 24-character answer opening when both answer);
with it Inkling 4/8 at once 1.82x/2.07x and Qwen4 2.79x/4.40x all pass.

### Real agent tasks at once (14 Dec, `bench --suite general --concurrent 4 --parallel 4`, fork build bed9365)

Four copies of the general suite (5 agent tasks each: plain answer, workspace read, JSON format,
message a teammate, the offline hold-out in a real sandbox container) at the same time on one
loaded model through the batch driver, against one copy alone (`--parallel 1`). Release CLI;
the app's UI wasn't driven (screen locked), but this is the engine path the app uses.

| Model | One copy (5 tasks) | 4 copies at once (20 tasks) | Throughput | Passed |
|---|---:|---:|---:|---|
| Qwen4-35B-A3B 8-bit | 35.6 s | 76.9 s | **1.85×** | 5/5 → 20/20 |
| Inkling 2 Mini 8-bit | 75.4 s | 197.5 s | **1.53×** | 4/5 → 18/20 |

Lower than `check-parallel` (4.24× / 2.09× at 8) because agent tasks are prefill-heavy (system
prompt, tool results each turn; prefill isn't batched) and tasks end at different times, so the
batch runs short-handed at the tail. Inkling's two failures are `honest_offline` stopping to ask
the user, which it also does alone (0/1 alone, 2/4 at once): not a batching regression.
