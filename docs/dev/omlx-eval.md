# oMLX as an engine — evaluation (board `omlx-eval`, 25 Nov)

Desk research only. oMLX was **not installed or run**: installing means downloading a DMG or a
Homebrew formula, which needs the user's go-ahead. Sources: the oMLX README and releases page
(github.com/jundot/omlx, read 25 Nov), omlx.ai, and our NOTES D-037/D-038/D-039.

## What oMLX is

- An **Apache-2.0 Python server** (3.11–3.13) on MLX. It is a fork and extension of vllm-mlx.
  Generation uses mlx-lm's `BatchGenerator`; the README doesn't name the mlx-lm version.
  Distributed as a menu-bar **DMG** (it bundles its own Python and ships its custom Metal
  kernels precompiled), as a Homebrew tap, or as source.
- **Continuous batching:** a first-come-first-served scheduler, 8 requests at once by default.
- **Paged KV cache:** prefix sharing and copy-on-write, in two tiers. A hot RAM tier, and an
  **SSD tier** (safetensors) that **survives restarts**, so a repeated prefix isn't recomputed.
  Optional 4- or 8-bit KV compression.
- **API:** OpenAI and Anthropic compatible (`/v1/chat/completions`, `/v1/messages`, embeddings,
  rerank, transcription). Tool calls are parsed on the server for many formats, including the
  Qwen3.5 XML format our models use. Reasoning is separated when streamed.
- **Models:** anything mlx-lm runs, VLMs through mlx-vlm, embeddings and rerankers. Several
  models can be loaded at once, with LRU eviction, pinning and an idle TTL. GGUF files are not
  run natively but through a separate engine ("Splash").
- **Network:** examples use localhost:8000. A non-loopback bind is refused without an API key.
  Admin endpoints need the key or an admin login.
- **Requirements:** macOS 15+, Apple Silicon. Some architectures (Qwen3.5 among them) need
  oMLX's custom kernels, or fall back to much slower paths.
- **Release cadence:** fast. v0.8.0 (18 Nov) to v0.8.3 (22 Nov 2026).

## Against what we have

| | MLX-Minions today | oMLX |
|---|---|---|
| Where inference runs | In-process, Swift (`MLXChatModel`, mlx-swift-lm 3.33) | A separate Python server process |
| Concurrency | D-037 interleaving (~1.1x at 4); batching waits on upstream #771 (D-038) | Continuous batching now |
| Prefix reuse | None across turns or restarts | RAM + SSD prefix cache that survives restarts |
| Tool calls / reasoning | Our parser, `ToolCallRepair`, `ReasoningSplitter` | Its own parsers (we'd lose repair unless we parse raw text) |
| Models | mlx-swift-lm architectures | mlx-lm + mlx-vlm (wider, and sooner) |
| Silent model switching | Never (ST-009) | LRU may unload; we'd have to pin |
| Footprint | One app | An app plus a Python stack updated on its own schedule |

## Fit with the house rules

- **Engine seam:** this works. A `ChatModel` over an OpenAI-compatible loopback endpoint is
  already half built (`OpenAIEndpointModel`, used for benchmark baselines; no tools yet). The
  same transport would serve D-039's llama-server.
- **"Reuse without coupling" / local-model-first / native-first:** oMLX is another product, in
  Python, with its own updater. Like llama-server (D-039, which the user accepted as a
  compromise), it would have to be optional, pinned to a version, and owned by us. That means
  started and stopped by the app, loopback only, an API key from the Keychain, and models
  pinned so it never switches silently.
- **Security:** no new exposure to agents (models aren't tools). It does add an unsandboxed
  local process with a Python dependency tree, which is supply-chain surface our Trivy and VEX
  process doesn't cover today.

## Recommendation (Claude's; the user decides)

1. **Keep the in-process engine as the default.** Don't replace it with oMLX.
2. **Worth having: one "external engine" backend** for any loopback OpenAI-compatible server
   (oMLX, LM Studio, llama-server). It would extend `OpenAIEndpointModel` with tool calls
   (send `tools`, read structured `tool_calls`, and fall back to our parser on raw text),
   reasoning, usage and cancel. The same code also covers D-039. Estimate: ~400–600 lines plus
   tests.
3. **Before committing to oMLX:** a one-hour spike, with the user's OK to install the DMG.
   Measure Qwen3.5-4B (8-bit) throughput at 1, 4 and 8 parallel agent turns against our
   interleaving, plus time-to-first-token on a repeated 6k-token agent system prompt with a warm
   SSD cache. Record the results in `performance.md`.
4. **The cheaper, native win oMLX points at: prefix caching.** Our agents resend the same long
   system prompt and tool list on every turn. Keeping each task's KV cache between its turns
   (and optionally on disk) could cut time-to-first-token on every turn after the first, with no
   new process. It's worth a spike of its own on mlx-swift-lm's prompt-cache API (`savePromptCache` / `loadPromptCache` in MLXLMCommon/KVCache.swift, present in our pinned 3.33).
