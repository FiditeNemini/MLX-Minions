# UI design options (p6-ui-options)

Offered 27 October 2026 (Claude), pulled forward to Phase 2–3 so the pick is ready before Phase 6
(NOTES D-012). **Status: decided 27 October 2026 — the hybrid (NOTES D-013).** Wireframes were shown in the session;
this file keeps the substance. Every option keeps the same pages (`Screen.swift`), Tweakbench tags,
theme tokens and the org theme (OP-009); they differ in what the window is organised around.

All three show the same core facts: the model's state (loaded model, running and queued counts),
a task's status (queued, running, waiting for you, review, done), streamed reasoning collapsed by
default, tool calls as compact rows, an `ask_user` question answered in place, and reviewed apply
for sandbox edits.

## A. Three-pane workspace (Mail / Xcode style)

Sidebar (Work / Automation / System, as the scaffold has now) → task list with status filters →
task detail with tabs: Activity, Output, Artifacts, Review changes. Toolbar: New task, Pause queue,
model status pill.

- **Good for:** many pages and dense information; closest to Minions' structure and to the scaffold;
  standard `NavigationSplitView`, so keyboard, accessibility and window restoration come free.
- **Weak at:** seeing several agents at once; follow-ups feel like form-filling.

## B. Task board (mission control)

Columns Queued · Running · Waiting for you · Review · Done; a ⌘K composer with grant chips
(Workspace, Sandbox, Web); an inspector for the selected card; other pages behind an icon rail.

- **Good for:** several agents at once, what needs you now, the Observer's Kanban built in.
- **Weak at:** reading long transcripts and reviewing diffs (the inspector is narrow); 15 pages
  behind icons hurt discoverability.

## C. Conversation-first (chat app style)

Agents and recent tasks on the left; the task is a thread: prompt, collapsed reasoning, tool-call
cards, inline diff with Review and apply, the answer; a composer at the bottom for follow-ups and
Continue, with agent and grant chips. Automation and System pages under "More" and Settings.

- **Good for:** Continue / follow-ups, `ask_user`, reading what the agent did; familiar from chat apps.
- **Weak at:** the queue overview and many concurrent agents; admin pages feel secondary.

## Recommendation

A hybrid: **A's three-pane shell** for navigation and the admin pages, **C's thread as the task
detail pane** (follow-ups, inline questions and reviewed apply read naturally), and **B's board as
the Observer page** (Phase 7's Kanban), reachable from the toolbar.

## Decision

**The hybrid** (user, 27 October 2026; NOTES D-013):

- **Shell (A):** `NavigationSplitView` with the Work / Automation / System sidebar, a task list with
  status filters, and a toolbar with New task, Pause queue and the model status pill.
- **Task view (C):** the selected task is a thread in the detail pane — prompt, collapsed reasoning,
  tool-call cards, inline diffs with Review and apply, `ask_user` answered in place, and a composer
  for follow-ups / Continue with agent and grant chips.
- **Observer (B):** the board (Queued · Running · Waiting for you · Review · Done) with an inspector,
  as the Observer page and from the toolbar; the Phase 7 viewer reuses it.
