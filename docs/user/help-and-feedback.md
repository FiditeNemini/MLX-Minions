# Help and feedback

MLX-Minions has a built-in **Help & Feedback** page (in the sidebar, under System) with two tabs: **Ask**,
a chat that answers questions about the app, and **Feedback**, which helps you write a bug report
or idea with diagnostics attached. Both run entirely on your Mac. **Help ▸ MLX-Minions Help**
(⌘?) in the menu bar opens it too.

## Ask

Type a question — how to do something, how a feature works, or which settings to use — and
press Return (or ⌘↩). MLX-Minions looks up the matching sections of the documentation built into
the app (the user guide and this page), then the built-in
default model (the one Settings ▸ Models marks as default, which tasks use too) writes an answer from those sections only. Each answer ends with **Sources**: click one to
read the documentation section it came from. Numbers like [1] in the answer point at them.

- **Your questions never leave the Mac.** Nothing is sent anywhere; the model runs on the GPU.
- **Follow-up questions work.** The last two questions and answers are kept, so "and for the
  other mode?" after a question about one mode's settings is understood. **New chat** (the pencil button) starts
  over.
- **It says when it doesn't know.** If the documentation doesn't cover a question, the answer
  says so and points at the closest thing it does cover, rather than guessing.
- **The first question takes longer.** The language model loads on first use (a few seconds if
  the model is already loaded for generation). If tasks are generating, the question
  shares the model with them like another task.
- **Without the language model** installed, Ask shows the matching documentation
  sections instead of a written answer.
- Answers come from a small on-device model: they can be wrong. Check anything important in the linked
  sources.

The assistant also sees a one-line summary of the app's current state — the default model, how many tasks are running, queued or waiting, and whether web access is on — so it can tailor settings
advice. It never sees your prompts, your files or your work.

## Feedback and diagnostics

Feedback is **off by default**. Turn it on in **Settings → Diagnostics & feedback → Enable
diagnostics**. While it is on, MLX-Minions keeps a short log of job outcomes and errors (for
example "task: completed in 12.3 s") — never prompts or content. The log is kept in memory only: the last 200 events, gone when you quit or
turn diagnostics off.

Then open **Help → Feedback**:

1. **In your words.** Pick the type (bug report, performance problem, idea, question) and
   describe what happened, what you expected, and the steps to reproduce it.
2. **Run diagnostics.** Local checks only, no network. Each line is ✓ (fine), ⚠︎ (worth a look)
   or ✗ (a problem):
   - **App** — version, backend (a placeholder backend means the models weren't found),
     capabilities.
   - **System** — macOS, chip, memory, thermal state, Low Power Mode.
   - **Storage** — whether the app's folders exist, and free space.
   - **Models** — the models folder, each model found and its size, which are loaded.
   - **Sandbox** — whether Apple Container is ready.
   - **Settings** — non-personal settings such as theme, web access, tasks at once and idle unload.
   - **Recent problems** — whether all agents are paused, how many tasks are queued and running,
     the newest errors in the audit trail by kind (for example "run_finished: step_limit ×2"), and
     the latest benchmark's result. Codes and counts only, never task text.
   - **Recent activity** (off by default) — the log above.
   Tick or untick a section to include it or leave it out.
3. **Draft with AI** (optional). The default model turns your description and the included diagnostics
   into **Summary**, **What happened**, **Likely cause** and **Suggested next steps**, citing the
   documentation; the sections it cites are listed under **Sources** at the end. It often points
   at a fix you can try straight away. Read and edit the draft — it can be wrong.

The right side shows **exactly what you'll share**. Personal details are replaced before the
model sees anything and again in the final text: the app's folders become placeholders such
as `<models>`, your home folder `~`, your account and computer names `<user>` and
`<host>`, and e-mail addresses, IP addresses, MAC addresses and UUIDs become placeholders. The
header counts how many were replaced.

**Nothing is sent automatically.** Use **Copy**, **Save…** (a Markdown file) or **Email…**,
which opens a draft addressed to the MLX-Minions team in your own mail app: you read it there
and send it yourself.

**Share with the Improver** keeps what you wrote (with the same personal details replaced, and
without the diagnostics) on this Mac for the **Improver** agent, which reads shared reports when
it looks for agents to improve. Nothing is shared until you press it. **Shared with the
Improver** below lists what it can read; the bin icon removes a report.
