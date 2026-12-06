# MLX-Minions — port and refactoring plan

Status: drafted 25 October 2026 (Claude); **reviewed by the user 27 October 2026** after Phase 1
(changes below; NOTES D-012).
The project board (`.claude/project-board.json`) mirrors the phases below; keep both in step.

## 1. What we are building

A pure Apple-stack Minions: **Swift 6, SwiftUI, MLX (mlx-swift-lm) and Apple Container**, with
every feature the Tauri app has today, packaged like KreaForge and MossForge (two-package engine
seam, Tweakbench, XcodeGen, signed and notarised DMG).

It follows ADR-014 in `../Minions/docs/DECISIONS.md`: **rebuild from the feature set, not a
line-by-line port**. Minions' docs, tests and benchmark suites are the spec for *what* it must
do; the *how* is designed fresh. One change from ADR-014, by the user on 25 October: the target
is **full feature parity**, not a smaller first release. The phases still reach a usable team
beta before parity (see the cut line in §6).

"MLX only" (user, 25 October): inference runs in-process on MLX. Minions' OpenAI-compatible
endpoint support (the Settings server) is not carried over for tasks. A loopback-only
`OpenAIEndpointModel` exists for benchmark baselines (`minions-mlx bench --endpoint`), never as a
task backend. The `ChatModel` protocol keeps the door open if that changes.

Tool contracts are our own (user, 27 October): the tuned model's tool calling is not tied to
Minions' exact tool names, so `BuiltinTools` keeps its names (`web_fetch`, not `web_scrape`) and
shapes; the benchmark checks map Minions' names to ours.

## 2. Containers and binaries: what goes away

Minions runs **6 service containers** in two zones, plus 2 bundled host binaries, plus the agent
sandboxes. On one Mac, most of that exists because a Tauri/Rust app needed separate services for
work that Swift and Apple's frameworks do in-process.

| Minions today | Native replacement | Saves |
|---|---|---|
| `broker` (Redpanda, BSL 1.1) | SQLite outbox + in-process event stream (`AsyncStream`) | 1 container, the BSL question |
| `minio` (MinIO, AGPLv3) | Content-addressed files in Application Support, SHA-256 checked | 1 container, the AGPL question |
| `llama-server` (bundled binary) | MLX model in an `actor`, in-process | 1 binary, the orphan-process risk |
| `edge` (access gateway + broker gateway + observer) | In-app loopback HTTP server (Network framework, as KreaForge's `KreaHTTPServer`) with separate app and viewer roles | 1 container |
| `fc-api` + `fc-playwright` + `fc-redis` (Firecrawl) | `WKWebView` with a non-persistent data store, routed through the egress proxy (`WKWebsiteDataStore.proxyConfigurations`), readable-text extraction, a search provider | 3 containers — **subject to the Phase 5 spike** |
| `minions-egress` (Go filtering proxy) | Swift filtering proxy in the app (`NWListener`), same allow/deny rules and Google Public DNS | 1 binary, the Little Snitch re-allow on every rebuild |
| Tor / wireproxy egress exits | Kept as optional containers (no Apple-native Tor); off by default | — |
| Worker sandbox + toolchain image | **Kept**: Apple Container, one hardened base image with reviewed, pinned tools (BL-005) | — |

**Result: no service containers by default.** Containers remain only for what they are good at:
isolating agent commands (and the optional egress exits). Earlier I said "one or two"; Redpanda
and MinIO are certain, the edge follows from moving the gateway in-app, and Firecrawl depends on
the spike.

**The trade-off to accept knowingly.** Today a malicious page is rendered inside a VM (the web
zone). With WebKit it is rendered in WebKit's sandboxed WebContent process on the host. That is
the same isolation Safari relies on, and the page still reaches the network only through the
filtering proxy, but it is a weaker boundary than a VM. **Fallback if the spike or the security
review says no:** one consolidated `web` container (headless browser + extraction) instead of
three.

## 3. Target architecture

```
MLX-Minions/
├── Sources/MinionsCore      domain types: agents, tasks, grants, chat, tool calls,
│                            status envelope v2, audit entries, artifacts (pure, Sendable)
├── Sources/MinionsEngine    protocols (ChatModel, SandboxRuntime, WebFetching, Store,
│                            CredentialStore, EventSink), StubBackend, and the pure logic:
│                            agent loop + budget, tool registry + grant enforcement,
│                            delegation, scheduler, help retrieval, redactor
├── Sources/MinionsCLI       `minions` (stub backend; capabilities, help-search, export)
└── MinionsMLX/
    ├── Sources/MinionsMLX     MLXChatModel (mlx-swift-lm, Qwen3.5), AppleContainerSandbox,
    │                          WebKitFetcher, EgressProxy, LoopbackServer (gateway/observer)
    ├── Sources/MinionsMLXCLI  `minions-mlx` smoke · ask · bench · model · check-queue
    │                          (serve · tune to come)
    └── Sources/MinionsApp     SwiftUI app; picks the backend in one line
```

- **Persistence:** one SQLite database (GRDB) in `~/Library/Application Support/MLX-Minions/` (D-015):
  agents, tasks, steps, messages, grants, schedules, templates, skills, the audit hash chain and
  the status outbox. Artifacts are files named by SHA-256 beside it. Credentials in the Keychain.
- **Concurrency:** UI stores `@MainActor`; the model is an `actor` with a single-flight queue
  (one generation at a time, others wait with a visible reason); sandboxes and web fetches run
  concurrently under explicit limits.
- **Sandbox runtime:** Phase 4 starts with the `container` CLI (proven in Minions, v1.6.0 here)
  behind `SandboxRuntime`, then evaluates Apple's `Containerization` Swift package in-process
  (removes the CLI dependency; needs macOS 26, which is the floor).
- **Distribution:** Developer ID, hardened runtime, notarised DMG. Not the App Store: the app
  drives containers and runs a loopback server, which App Sandbox rules out.

## 4. Feature inventory

The parity checklist is `docs/dev/requirements.md` (RT-001…). Every Minions feature has an id,
its source module in `../Minions/src-tauri/src/`, and the phase that delivers it.

## 5. Phases and gates

Each phase ends with its gate green, a commit, the board updated and the handover rewritten.

| Phase | Board id | Delivers | Gate |
|---|---|---|---|
| **0 Scaffold** | `p0` | This repo: two packages, StubBackend, app shell with every page, Tweakbench, scripts, plan | `Scripts/validate.sh` green; `minions-mlx smoke` passes; app launches |
| **1 Inference** ✓ | `p1` | `MLXChatModel` on Qwen3.5-4B: streaming, Qwen tool-call parsing, cancellation, single-flight queue; model store (pinned revision, per-file SHA-256, resumable, Hugging Face); `minions-mlx ask`, `bench`, `model`, `check-queue` | The 4 model-only benchmark cases run; scores and tokens/s recorded beside the llama-server baseline in `docs/dev/performance.md` (done 27 Oct) |
| **2 Data model** ✓ | `p2` | GRDB store, migrations, audit hash chain, status outbox + event stream, artifact store, Keychain credentials; `TaskLedger` ties a task change to its status event and audit entry | Unit tests, including ports of Minions' store, audit and task-status tests (done 11 Nov: 172 tests) |
| **3 Agent loop** (gate met 13 Nov; Continue `p3-continue` built and checked live 14 Nov) | `p3` | Queue, budget (steps, tokens, wall clock), host tools, `ask_user`, follow-ups/continue, delegation, messaging with artifact attachments; per-step sampling and `enable_thinking` (was `p1-sampling`); queue wait with 3 agents at once; resident memory of the loaded model | Scripted fake-model tests for loop, budget and grants; live acceptance on the real model; **bench:** the 3 workspace cases and `message_teammate` run through the loop, model-only pass rate no worse than Phase 1 |
| **4 Sandbox** | `p4` | Offline per-task sandbox, hardened toolchain image (Minions' pins first), isolated editing + per-file reviewed apply | Live sandbox tests: offline proven, no host mounts, apply refuses unreviewed files; **bench:** the 5 sandbox cases run, earlier pass rates held |
| **5 Web** | `p5` | Swift egress proxy, WebKit fetcher, search, per-task `web_search` / `web_fetch` grants; **spike: WebKit vs one `web` container** | **bench:** the web suite (3 cases) passes; decision recorded in NOTES.md |
| **6 UI** | `p6` | UI layout decided 27 Oct (hybrid: three-pane shell, thread task view, board Observer; D-013, `ui-options.md`); every page in SwiftUI with Tweakbench tags; theme template + one org theme (BL-006); safe markdown; first-run checklist with the model download (`DefaultModel`, the store's progress callback, adopting a matching folder) | Each page rebuilt and checked in the app; XCUITests from the first screen |
| **7 Observer** | `p7` | Loopback server with app and viewer roles; Kanban, map, statistics, shared recordings; served viewer page for other people | Viewer sees content-free events only (test); recordings replay |
| **8 Operations** | `p8` | Schedules, templates, notifications, backup/restore, reset + demo seed, diagnostics, Help & Feedback (DevTools template; reports by email via the share sheet, BL-003), skills repo + wizard (BL-004), tuner, benchmarks page, egress exits, self-healing sandbox images | Each feature's Minions test ported; Help tests (retrieval, redactor, no home paths in docs) |
| **9 Release** | `p9` | Importer from Minions (agents, templates, schedules, history), signing, notarisation, DMG, build numbers | `Scripts/release.sh` verifies and staples; clean-account install checked |

## 6. Cut line for the team beta

Phases 1–6, plus Help & Feedback and the Phase 9 release pipeline, make a usable beta: agents
that work, in sandboxes, with web research, in a complete UI. Phases 7–8 then close the gap to
full parity. Minions (Tauri) keeps serving the testers until the beta replaces it.

## 7. Risks and spikes

1. **Qwen3.5 in mlx-swift-lm** — *resolved in Phase 1:* the user's tuned model loads text-only,
   streams, and tool calls parse. **Keep the vision weights:** they are needed later for tasks
   that include an image (e.g. "build a UI that looks like this screenshot", RT-006). Don't ship a
   text-only variant.
2. **Throughput** — *measured in Phase 1:* ~110 tok/s decode, one generation at a time, 55 ms
   handover after a cancel. Reasoning length, not decode speed, dominates wall time. Phase 3
   measures queue wait with 3 agents at once; batching only if those numbers call for it.
3. **Memory.** Users will load other local MLX models, including 70–150B VLMs (RT-007), so a fixed
   per-model budget doesn't hold. **Always measure with the model actually specified**, and use the
   machine's maximum memory against the loaded model's resident size as the base for every
   comparison. Admit a model only if it fits; unload when idle.
4. **WebKit as the scraper** (§2). Headless `WKWebView` off-screen, proxy configuration, and
   pages that block non-Safari agents. Phase 5 spike with the fallback ready.
5. **Containerization package vs `container` CLI.** Start on the CLI; switch only if the package
   is stable and removes real friction.
6. **The worker inside the sandbox is Go** (`../Minions/sandbox/worker.go`). It runs in the Linux
   VM, not in the app, so it doesn't break "pure Apple". Rewriting it in Swift (Static Linux SDK)
   is optional; decide in Phase 4.

## 8. What carries over from Minions

- The docs (user guide, settings guide) as the starting Help corpus, rewritten per feature.
- Benchmark and acceptance suites (`src-tauri/src/engine/bench.rs`) as the quality baseline.
- The hardened base image, toolchain image and their VEX process.
- The observer's served web viewer (static assets) for remote viewers.
- The non-negotiables in `AGENTS.md`.
