# Requirements — Minions feature parity

Every feature of Minions (Tauri, 1.1.0 build 228) with its source in `../Minions/` and the phase
that delivers it here (`docs/dev/plan.md`). Cite ids in commits, tests and board items. Status:
`todo` until the feature's gate passes in this app.

## Inference and models

| Id | Requirement | Minions source | Phase |
|---|---|---|---|
| RT-001 | In-process model, streamed output, cancellable | `inference.rs`, `provider.rs` | 1 |
| RT-002 | Tool calls parsed from model output and validated against the tool schema; reasoning kept apart from the answer | `engine.rs` | 1 |
| RT-003 | Model store: first-run download with pinned revision + per-file SHA-256, resumable, from Hugging Face; larger models on demand (BL-002) | `setup.rs` | 1 |
| RT-004 | Benchmark suites (incl. Web research), throughput, context-size runs; Benchmarks page | `benchmark.rs`, `engine/bench.rs`, `metrics.rs` | 1, 8 |
| RT-005 | Tuner (on demand) with proposal cards | `tuner.rs` | 8 |
| RT-006 | Image input to tasks through the model's vision path (e.g. "build a UI that looks like this"); the default model keeps its vision weights | new (D-012) | after beta |
| RT-007 | User-chosen local MLX models, including 70–150B VLMs; admitted against the machine's maximum memory, measured with the model actually loaded | new (D-012) | 3, 6 |
| RT-008 | Long tasks compact their conversation before the context window fills, keeping headroom (16K default) and a recent tail; stored history untouched; context limit per model (default: its own window) and per agent, the smaller applies | new (D-079, D-081) | after beta |

## Agents and tasks

| Id | Requirement | Minions source | Phase |
|---|---|---|---|
| RT-010 | Agent profiles; profile wizard drafting with the local model, nothing saved until Save | `domain.rs`, `wizard.rs` | 3, 6 |
| RT-011 | Task queue, states (queued/running/waiting/completed/failed/cancelled), budgets | `engine.rs`, `store.rs` | 2, 3 |
| RT-012 | Read-only workspace tools | `workspace.rs` | 3 |
| RT-013 | `ask_user` and follow-ups / Continue | `engine.rs` | 3 |
| RT-014 | Delegation between agents, visible in the observer | `delegation.rs` | 3, 7 |
| RT-015 | Messaging between agents with artifact attachments (delivery grants read access) | `messaging.rs` | 3 |
| RT-016 | Artifacts: tools, preview with SHA check, Stage into a stopped isolated task, Save as… | `artifacts.rs` | 2, 3 |
| RT-017 | Safe markdown rendering (no raw HTML, links and images as text), Markdown/Plain toggle | `src/SafeMarkdown.tsx` | 6 |
| RT-018 | Skills repository, skills wizard, per-agent skills (BL-004) | new | 8 |
| RT-019 | Templates (save and start from) | `src/Templates.tsx` | 8 |
| RT-020 | Schedules | `schedule.rs` | 8 |

## Sandbox and security

| Id | Requirement | Minions source | Phase |
|---|---|---|---|
| ST-001 | Offline per-task command sandbox on Apple Container; no host mounts, sockets or shell fallback | `sandbox.rs`, `sandbox/` | 4 |
| ST-002 | Isolated editing with per-file reviewed apply; conflicting user edits preserved | `changes.rs` | 4 |
| ST-003 | One hardened base image with reviewed, pinned tools; 0 vulnerabilities target, honest VEX (BL-005) | `sandbox/Dockerfile`, `infrastructure/vex` | 4 |
| ST-004 | Per-task web grants through a filtering egress proxy (Google Public DNS) | `web.rs`, `egress.rs` | 5 |
| ST-005 | Optional egress exits (VPN via WireGuard, Tor) | `vpn.rs` | 8 |
| ST-006 | Service credentials in the Keychain | `keychain.rs`, `integrations.rs` | 2 |
| ST-007 | Audit log as a hash chain; Audit page | `audit.rs` | 2, 6 |
| ST-008 | Gateway authority split between app and viewers | `access_gateway.rs` | 7 |
| ST-009 | No automatic task replay; no silent model switching | AGENTS.md | all |

## Observability

| Id | Requirement | Minions source | Phase |
|---|---|---|---|
| OB-001 | Content-free status events (envelope v2) from a durable outbox | `task_status.rs` | 2 |
| OB-002 | Observer: Kanban, animated map (four layouts, replay), Statistics | `infrastructure/observer` | 7 |
| OB-003 | Shared recordings (up to 5 ranges) for viewers | `recordings.rs` | 7 |
| OB-004 | Dashboard widgets | `src/Dashboard.tsx` | 6 |
| OB-005 | Notifications | `notices.rs` | 8 |

## Operations and support

| Id | Requirement | Minions source | Phase |
|---|---|---|---|
| OP-001 | First-run checklist | `setup.rs`, `src/Setup.tsx` | 6 |
| OP-002 | Sandbox image health: self-healing and automatic image updates when idle | `services.rs` | 8 |
| OP-003 | Backup and restore | `backup.rs` | 8 |
| OP-004 | Reset Minions + demo seed | `reset.rs`, `demo.rs` | 8 |
| OP-005 | Diagnostics (Copy diagnostics) | `diagnostics.rs` | 8 |
| OP-006 | Help → Ask, docs-grounded and cited, from the app's own model | `help.rs` | 8 |
| OP-007 | Help → Feedback: redacted, AI-drafted report; sent by email from the user's mail app (BL-003) | `feedback.rs` | 8 |
| OP-008 | Build numbers, signing, notarisation, DMG | `scripts/build-dmg.py` | 9 |
| OP-009 | One org theme as build-time branding (BL-006) | new | 6 |
| OP-010 | Import from Minions: agents, templates, schedules, history | new | 9 |

## Self-evolution (D-082, docs/dev/self-evolution.md)

| Id | Requirement | Minions source | Phase |
|---|---|---|---|
| SE-001b | The Tuner reads its model's improvement memory (scope: model + task type) before proposing and records each measured proposal as an attempt; the user's decision on the proposal decides the attempt; held-out results never reach it | new (D-082) | after beta |
| SE-001 | Improvement memory in the app's database: root-cause hypotheses, attempts with prediction (before measuring) and observed outcome, the user's decision and provenance; proposers read a bounded digest that never includes held-out results | new (arXiv 2611.18856) | after beta |
| SE-002 | Problems mined from real task history (failure reasons, refused calls and web addresses) as content-free evidence, stored per agent and shown to the Coach as counts; linking to hypotheses comes with SE-006 | new | after beta |
| SE-003 | One base model with an optional LoRA adapter per agent | new (harness-hub) | after beta |
| SE-004 | Training traces: verified successes with memory labels (built 1 Dec, D-102: CLI `minions traces`; 2 Dec, D-103: Training Example menu in the task thread) | new | after beta |
| SE-005 | LoRA training in MLX Swift on those traces | new | after beta |
| SE-006 | Improver agent: read tools over memory, history, help and feedback; proposal cards only (slice 1 built 30 Nov: grant, read + propose tools, cards, measure) | new | after beta |

## Not carried over

- OpenAI-compatible endpoints and the bundled `llama-server` (user: MLX only).
- Redpanda, MinIO, the edge container and (subject to the Phase 5 spike) Firecrawl: see plan §2.
- The Local services panel as such: with no service containers it becomes sandbox image health (OP-002).
