# Safety monitor — design notes (user, 24–25 Nov; slices 1–2 built 25 Nov, D-065/D-066)

A **full-detail, owner-only** view of what agents are doing, built into MLX-Minions (not the
browser observer). The observer is deliberately content-free for viewers (OB-001, D-052/D-061);
this is the opposite: one place where the owner sees every action **with its content**, live, to
watch for unsafe behaviour.

## What it would show

- **The map, natively.** The observer map's model and four layouts (Columns, Orbit, Noir,
  Transit; D-063) drawn in SwiftUI (Canvas/TimelineView) instead of SVG, so it can be clicked:
  select an agent, a pulse or a task to open its detail.
- **A live action stream.** Every step as it happens: the task's request, each model turn
  (optionally the reasoning), each tool call **with its arguments** and **result**, sandbox
  commands and their output, web searches and fetched URLs (and refusals by the egress policy),
  messages between agents with their text, delegations, artifacts staged and changes applied,
  questions to the user and answers, budget stops, cancellations.
- **Per task / per agent drill-down:** the full thread, the grants it ran with, the audit chain
  entries for it (verified), time and tokens.

## Sources already in the app

- Task steps (`stores.tasks.detail(id:)`): requests, model turns, tool calls/results, notes.
- The audit chain (hash-chained, verifiable): every action incl. web requests and refusals.
- The status outbox (content-free, ordered): the live "something happened" signal to refetch
  detail cheaply — the same feed the observer already folds into a board.
- Messages, artifacts, sandbox sessions, the egress proxy's audit entries.

## Decided (user, 24 Nov)

1. **Its own window** (e.g. on a second screen), opened from the app (menu + a toolbar button).
2. **Flag risky events** and add a **Pause All Agents** button. Pause is an explicit,
   audited control that stops new turns for every running task; Resume continues them.
3. **Reasoning folded away but expandable** per turn; long outputs likewise.
4. **Live and searchable history**, kept for **training later**: so the record should be
   complete and exportable (task, turns, tool calls and results, outcome, flags), with the
   export format chosen with training in mind (e.g. JSON Lines per task/turn).

## Settled (user, 25 Nov) — built as D-065

- **Flags:** egress refusals, risky sandbox commands, tools refused for a missing grant and
  refused applies are **high** and notify; repeated failing calls and ≥80% of the budget are
  **low** (monitor only).
- **Pause:** the running turn finishes, its tool calls hold until Resume; queued tasks stay
  queued; schedules that come due are skipped.
- **History:** the store's own steps and audit chain, kept until the task is deleted; search is
  a store query. **Export:** everything (reasoning, full arguments and results, outcome, flags).

## Slice 2 (25 Nov, D-066)

- The native map: Columns/Orbit/Noir/Transit drawn with Canvas from `MapGeometry`
  (Presentation, tested), pulses from the app's status events, click an agent or a dot to open
  its task.

## Constraints to keep

- Owner-only and in-process: no network listener, nothing leaves the Mac.
- Read-only: watching never changes a task (any "pause" is an explicit, audited control).
- Model output and tool results are untrusted text: shown as plain text or the safe markdown
  renderer, never interpreted.
