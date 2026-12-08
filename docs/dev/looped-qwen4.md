# Looped-Qwen4-35B-A3B: fit with our Qwen4 setup (research, 7 Dec 2026)

Source: model card and `ckpt_best.json` of
[`sliderforthewin/Looped-Qwen4-35B-A3B`](https://huggingface.co/sliderforthewin/Looped-Qwen4-35B-A3B)
(MIT). Read only; nothing downloaded. Numbers below are the card's, not ours.

## What it is

A 23 MB "recurrent depth" sidecar for the **unchanged** Qwen4-35B-A3B base weights. Layers 12–27
(the middle 16 of 40, four `[3 GatedDeltaNet + 1 sparse attention]` blocks) run **T = 2 or 3
times** per token. Layers 0–11 and 28–39 run once. Two kinds of tensor are added: a rank-128
"workspace entry" into the 4-stream HyperConnection residual, and four cross-pass mixers at
L15/19/23/27. All LoRA B matrices in the published checkpoint are exactly 0, so there are no
LoRA GEMMs at runtime.

The card claims, at T = 3 versus stock: LiveCodeBench v6 48 → 67 %, LCB Hard 18 → 30 %,
AIME24 87 → 93 %, BFCL tool calling 90 → 93 %, and no regressions on 8 suites (681 problems).
The suites are small (30–164 problems each), so expect a few points of noise. The tool-calling
and coding gains are the ones that matter for our agents.

## Fit

- **Same base, and our model matches.** Our pack `Qwen4-35B-A3B-MLX-8bit` is `qwen4_moe` with
  40 layers, hidden size 2048, `hc_count` 4 and PLE, the architecture the card describes. The
  sidecar targets the bf16/FP8 base; on 8-bit weights the gain is plausible but unmeasured.
- **Runtimes it supports:** `sushi` (Zig) and Hibana, plus vLLM. There is no mlx-swift-lm
  support. The `mlx/default_t3` bundle (`loop_adapter_mlx.safetensors` + a JSON contract,
  `delta_rms_match: true`) is the format nearest to ours.
- **Where it would go:** text runs through the library's `Qwen4ExpModel` (mlx-swift-lm), and
  we can't loop layers inside that. Our own `Qwen4VL.swift` holds the full layer stack (the
  image path), so the loop could be added there: prelude → core ×T with the entry and mixers
  → coda. Text would then also run on our model (D-134 uses the library for text).
- **Cost:** a token computes 12 + 16·T + 12 layers instead of 40, so T = 3 is 1.8× and
  T = 2 is 1.4×. Decode at 44.6 tok/s would drop to about 25–32 tok/s; since this is an MoE
  model with A3B active, some of that is memory-bound and might be cheaper in practice. Each
  pass needs its own GatedDeltaNet state and attention KV for the 16 core layers. That makes
  the cache for those layers up to 3× bigger and touches our prompt cache (D-084) and
  admission estimate.
- **Grant and safety:** it's an extra weights file from a third party (MIT). It's safetensors,
  not pickle, so we'd pin it by hash like the team models (`RecommendedModels`).

## Experiment (D-140, branch `feat/looped-qwen4`)

Built: `Qwen4Loop.swift` (adapter), loop in `Qwen4VL.swift`'s forward, `minions-mlx check-loop
--model <Qwen4> --loop models/loops/Looped-Qwen4-35B-A3B/mlx/default_t3 --text <file>`.

First run (7 Dec, Debug CLI, Qwen4-35B-A3B 8-bit, 666 tokens of docs/user/index.md, greedy):

| | NLL | decode | Fibonacci answer |
|---|---:|---:|---|
| T=1 | 2.05883 | 10.9 tok/s | correct |
| T=3 | 2.05827 (−0.00055) | 5.5 tok/s | correct, slightly tidier |

So the port runs and stays coherent, and the loss moves the right way, but by a tenth of the card's
held-out gain (our text is Markdown docs; their validation set is reasoning/code). Speed halves,
more than the 1.8× layer count suggests. Debug numbers; the Release library path runs 44.6 tok/s.
Release run (8 Dec, Release CLI, same model, prompt and settings; text: all of
`docs/user/index.md`, 18,523 tokens rather than the Debug run's 666, so the two NLLs can't be compared):

| | NLL | decode | Fibonacci answer |
|---|---:|---:|---|
| T=1 | 1.62126 | 44.3 tok/s | correct |
| T=3 | 1.61969 (−0.00157) | 23.2 tok/s | correct, `n <= 1 { return n }` |

Release T=1 matches the library text path (44.6 tok/s), so our forward costs nothing extra at T=1.
T=3 is 1.91× slower, close to the 1.8× the layer count predicts: the core loop isn't
memory-bound enough to come cheap. The NLL gain is still about a fifth of the card's held-out figure.
### Two passes (8 Dec, Release)

`mlx/default_t2` (sha256 29ad0883…, the Hub's LFS hash), same check, the guide then 18,843 tokens:

| | NLL | decode | Fibonacci answer |
|---|---:|---:|---|
| T=1 | 1.62506 | 41.3 tok/s | correct |
| T=2 | 1.62503 (−0.00003) | 28.8 tok/s | correct, shorter (75 tokens) |

1.43× slower, as the layer count predicts (1.4×); the NLL barely moves.

### Code bench (8 Dec, Release)

`minions-mlx bench --suite code --repeats 3 --loop <default_t3> --loop-passes 1|3`, temperature
0.6 (the suggested coding setting), both runs on our own Qwen4 forward, with real sandbox tasks:

| | passed | hold-out | median wall | decode | turns (median / max tokens) |
|---|---:|---:|---:|---:|---|
| T=1 | 12/12 | 3/3 | 10.3 s | 42.6 tok/s | 44 turns, 51 / 271 |
| T=3 | 12/12 | 3/3 | 19.0 s | 23.0 tok/s | 42 turns, 55 / 249 |

Both depths pass every case, so our code suite is too easy to show the card's LiveCodeBench gain.
The only measured difference is cost: tasks take about 1.8× as long. **Reading:** no reason to put
the loop in front of agents now. Telling it apart needs harder cases (multi-file fixes, failing
tests to iterate on, LCB-style problems), or the card's own suites run here.

Not yet: harder code cases; a numerical check against the Python reference (no reference run).

## Suggested path

1. **Spike (about a day of GPU and CPU):** load `mlx/default_t3` into a fork of `Qwen4VL`'s text
   forward and check NLL parity against the card's `nll_t3` and against T = 1 =
   stock (`--compare-text`). Then `bench --suite code` T = 1 vs T = 3 for quality and tok/s.
2. If it helps: a per-profile "Depth (loops)" setting (1/2/3) on Qwen4 profiles, defaulting to
   1. Code profiles could suggest 3. This sits naturally beside D-139's suggested settings.
3. Ship the sidecar from the team HF repo, pinned.

Risks: a one-person research release with day-old claims; the spec (`delta_rms_match`) is still
changing; 8-bit weights untested; the slower decode cuts into the batching gains we are
waiting for (D-038).
