# MLX-Minions user guide

MLX-Minions runs AI agents on this Mac with a local MLX model. You give an agent a task; it works
through it with the tools you allow (a folder to read, an offline sandbox, the web, other agents)
and you review anything it wants to change. This guide is also what **Help & Feedback ▸ Ask**
answers from.

## The first launch (Setup)

The first time MLX-Minions opens, it shows **Setup**: a checklist that looks at this Mac and
offers one button for each thing missing. You can leave and come back (**Check Again** in the toolbar
reads everything afresh); Setup stays in the sidebar under System.

- **The model** (required): **Download Model** fetches Qwen3.5-4B (about 5 GB) from Hugging
  Face, pinned to one revision, and checks every file's SHA-256 before using it. The progress,
  speed and time left show as it goes. **Pause** keeps what is downloaded; **Resume Download**
  (also after quitting) picks up where it stopped. If you copied the model folder in by hand,
  **Check and Use** checks it and uses it if every file matches. A finished download is usable
  at once. Until a model is installed, tasks can't run and a bar at the top of the window says
  so (**Set Up…** opens Setup).
- **Apple's container tool, the container service and the sandbox image** (optional, for tasks
  with the Sandbox): **Get the Installer** opens Apple's download page, **Start the Service**
  starts it (the first start also downloads Apple's Linux kernel), **Download Image** fetches
  the sandbox image by its pinned digest (otherwise the first Sandbox task does).
- **Starter teams** (optional): tick the ready-made teams you want (see "Add a ready-made team")
  and click **Add Selected**. Each row shows the team's agents, the most access any of them can
  be given, and how many task templates come with it.

**Start Using MLX-Minions** is on once the model is loaded; **Skip for Now** goes straight to
the Dashboard.

### How do I download the recommended models?

Setup's **Team models** list holds the models MLX-Minions is tuned for: Qwen4 35B-A3B (general
work and coding), Inkling 2 Mini (research and writing), and Ornith 1.5 9B and Qwen3.5 4B (small
starters). All four can look at images. Each row says how much memory it suggests and warns
when your Mac has less.

They come from a private Hugging Face repo, so you need a Hugging Face account with access to
it and a **read token** (huggingface.co ▸ Settings ▸ Access Tokens). Paste the token and click
**Save Token**: it is kept in your Keychain and sent only to huggingface.co. Then click
**Download** on the models you want. A download can be paused and resumed, and every file is
checked when it arrives. Installed models appear in the model picker straight away.

## The window

The sidebar lists the pages in three groups: Work (Dashboard, Agents, Tasks, Artifacts,
Messages, Observer), Automation (Schedules, Templates, Skills, Toolsets, Benchmarks, Tuning)
and System (Audit, Backup, Setup, Help & Feedback). The toolbar's **New Task**
button (⌘N) opens the task composer; the pill beside it names the model and says what the queue
is doing: how many tasks are running, queued, or waiting (for your answer or for a subtask), or
"idle". Click the pill to choose the default model from the installed ones (loaded ones say so),
or to open Settings ▸ Models. Settings are under **MLX-Minions ▸ Settings…** (⌘,).

### Dashboard

What needs you (tasks waiting for an answer), what is running or queued, the latest finished
tasks, today's count, and whether the model, the sandbox, web access and the Observer are ready. Click a task
to open it on the Tasks page.

### Launch services that are not running (container service, model, web)

When something isn't running, its card has a button to start it: **Start Container Service**
(the sandbox; the same as `container system start`), **Download Sandbox Image** when the image
is missing, **Get Apple Container…** when it isn't installed, **Load Model** when no model is
loaded (otherwise the first task loads it), **Turn On Web** and **Start Observer**. A spinner
shows while it starts; if it fails, the card says why.

## Models: add one, choose one

MLX-Minions runs MLX models on this Mac. Each model is a folder in the models folder,
`~/Library/Application Support/MLX-Minions/Models`.

### Add a model

1. Get the model as an **MLX model folder** (for example one downloaded from Hugging Face's
   `mlx-community`): a folder with `config.json`, the tokenizer files and `.safetensors` weights.
   Or as a **GGUF model folder**: a folder holding one `.gguf` model file (see "Use a GGUF model").
2. Open **Settings ▸ Models** and click **Add Model…** (under the list).
3. Choose the model folder and click **Open**. MLX-Minions checks it (an MLX folder needs
   `config.json`, `.safetensors` weights and a tokenizer; a GGUF folder one `.gguf` model file)
   and copies it into the models folder; the original
   stays where it is. A large model takes a while to copy; the list shows the progress line.
4. The new model appears in **Installed models**. Click **Make Default** to use it for tasks,
   or pick it for one agent with **Model** on the **Agents** page.

You can also drag a model folder into the models folder yourself (**Show in Finder** opens it);
it appears within a minute.

The first model (Qwen3.5-4B) is downloaded by **Setup** (see above). There is no download
button for other models yet.

### Use a model another program serves (external engine)

If a model runs in another program, such as oMLX, LM Studio or llama-server, on this Mac or
another machine on your network, Settings ▸ Models ▸ **Add External Engine…** adds it as a
model. Give it a name, the address (for example `studio.local:8000`), the **API style** the
server speaks (**OpenAI style**, `/v1/chat/completions`, or **Claude style**, `/v1/messages`),
an API key if the server needs one (kept in the Keychain), and the model id (**Fetch Models**
asks the server). **Test** sends one short request; **Add** saves it. It then appears with your
other models ("External: …") and agents can use it like any other; nothing is downloaded and it
uses no memory on this Mac. Only addresses on this Mac or your local network are allowed: the
prompts and the files your agents read go to that machine (over `http`, unencrypted on your
network). Remove it like any model. The default model never changes by itself when you add one.

### Use a GGUF model

Models that have no MLX version can run as **GGUF** files on llama.cpp's `llama-server`, which
ships inside MLX-Minions. Put each GGUF model in its own folder in the models folder (or use
**Add Model…**): one `.gguf` model file (a model split into `-00001-of-0000N` parts counts as
one), plus at most one `mmproj` file for models that can see images. The folder's name is the
model's name. It then appears everywhere models do: **Make Default**, an agent's **Model**, the
task's model line, model profiles.

A GGUF model starts its own `llama-server` the first time a task uses it, on this Mac only
(127.0.0.1) with a key that changes every launch, and it stops when the model is idle, when
memory is needed for another model, or when you quit. Tools, reasoning and **generations at
once** work as with MLX models. If the server can't start, the task fails and says why; it
never switches to another model by itself.

### Remove a model

There is no remove button. Make another model the default first (**Make Default**), make sure
no running task uses the one you are removing, then **Show in Finder** and move its folder to the
Trash. It leaves the list within a minute.

### Choose and manage models

Settings ▸ Models lists every MLX model folder in the models folder with its size, whether it is
loaded, and which is the default. **Make Default** switches the default (for tasks not yet
started); so does choosing a model from the toolbar's model pill. Tasks use the default unless their agent names a model (**Model** on the Agents page).

A model loads when a task first needs it and stays loaded while memory allows; when a new one
doesn't fit beside the others, the least recently used unloads first, and a model too big for
this Mac is refused with the sizes. **Unload idle models** frees memory after 15 minutes, 1 hour
(the default), 4 hours, or never. **Tasks at once** (default 4) and **Generations at once per
model** (default 4) let several tasks use the models together, on one model or several; each
generation is then slower and the total about the same, so a short task no longer waits behind
a long one. A model is never unloaded while it is generating. Each task shows the model it ran
on, its kind of work and its profile version.

**Prompt cache per model** (default 2 GB; Off, 1, 2, 4 or 8 GB) keeps what a model has already
read, so agents answer sooner. A model given a larger context limit gets a bigger cache to match
(about 5 GB at 128K and 10 GB at 256K on the 9B); the setting is the least it gets. That covers an agent's instructions and tools, shared by all its
tasks, and each task's conversation up to its latest turn. On the bundled models, a new task's
first reply starts in well under a second instead of 1.5–2.5 s, and later turns about 3–5x
sooner than without it. What a task sees and writes is exactly the same with the cache on or
off. The memory is counted when deciding which models fit, and is freed when the model unloads.
Turn it Off if memory is tight.

### Model profiles

Select a model in Settings ▸ Models, pick a kind of work (General, Code, Research, Writing; New
Task asks which a task is), and set any of temperature, top-p, top-k, min-p, repetition penalty,
maximum tokens, **Thinking** (Model default, On or Off: whether a thinking model reasons before
it answers; Off is faster and uses fewer tokens) and text added to the system prompt (blank
keeps the default). **Save as New
Version** adds a version; versions are never changed, and **Restore** saves an older one again
as the newest. A task records the version it starts with. A kind of work without its own
profile uses the General one.

#### Which settings suit each kind of work?

For the team's models (Qwen4, Qwen3.5, Inkling 2, Ornith) the editor shows **Suggested**
settings for the kind of work you picked, with where the numbers come from. **Use Suggested**
fills the editor; nothing changes until you **Save as New Version**. For Qwen models, Code runs
cooler (temperature 0.6) than General and Research (1.0, top-p 0.95, top-k 20), and Writing turns
Thinking off (0.7, top-p 0.8), since prose gains little from it. Code and Research also allow
longer answers, at most half the model's context limit. Inkling 2 and Ornith publish few or no
settings, so theirs are starting points: the Tuner can improve them.

**Maximum tokens** is how much the model may write in one turn, its thinking included. Left
blank, it is 8,192, or a quarter of the model's context limit if that is smaller. When a
thinking model spends the whole turn thinking without an answer, the task doesn't fail at once:
the thread says so and the turn runs again with up to twice the room (as much as the context
limit leaves), and the task keeps that larger limit. If there is no room left to grow, the task
fails with "ran out of room while thinking"; raise the model's context limit (or Maximum
tokens, if you set it lower), or set Thinking to Off for that kind of work.

## Agents

An agent is a name, instructions, and what its tasks may be given. A task runs from a copy of its
agent taken when it started, so edits change only later tasks.

### Create an agent

On the **Agents** page, click **New Agent**. Give it a name and instructions, and tick what its
tasks may use (Workspace, Sandbox, Web, Onion, Messaging, Delegation); **Save** stores it. **Draft with
the Model…** asks the model on this Mac to write a name and instructions from a description (or
to revise the current ones); you see the draft first and **Use This** puts it in the editor.
Nothing is saved until you press Save, and the model never chooses what the agent may use. The
first time you open New Task with no agents, **Create Scout** makes a starter agent.

### Edit an agent, choose its model, or delete it

Select the agent on the Agents page, change it, and click **Save**. To give an agent its own
model, choose one under **Model** in its editor (otherwise it uses the default model). The
editor also sets its **Skills** (up to eight) and its **Toolset**. Under each grant in **Tasks may
give it**, the tools it turns on are listed (**All 4 tools**): untick any this agent shouldn't have,
for example `run_command` for an agent that should only read. It never adds anything a grant
doesn't give, and the tools that need no grant (asking you, artifacts) can't be switched off. The
agent is told the tool is switched off if it tries one. **Delete…** removes an agent that
has never run a task; an agent with task history can't be deleted, so that history stays
readable (rename it or take away what it may use instead).

### Group agents into teams

A **team** is a label that groups agents on the Agents page by what they do, such as
Coding or Novel Writing. Type a team name in an agent's **Team** field (a new name starts a
new team), right-click an agent ▸ **Move to Team**, or right-click a team's heading ▸
**Rename Team…** (blank ungroups it). Agents without a team are listed under No Team. A
team grants nothing: each agent keeps only the grants its own profile allows.

### Colour, collapse and arrange teams

Click a team's heading to collapse or expand it (a collapsed heading shows how many agents it
holds); right-click a heading for **Collapse All** and **Expand All**. Right-click a heading ▸
**Colour** to give the team a colour: a dot by the heading and by each of its agents. To
rearrange teams, drag a heading onto another one (it moves in front of that team; drop it on
No Team to move it to the end), or right-click ▸ **Move Up** / **Move Down**. Colours and order
are kept with your data (and its backups) and follow a team when you rename it; which teams are
collapsed is remembered on this Mac.

### Add a ready-made team

Agents ▸ **Add Team** adds a ready-made team with its task templates (only names you don't
already use); Setup and Backup ▸ **Add Starter Teams…** let you tick several at once:
- **Coding**: **Orchestrator** (plans, hands steps to the others, has the work checked),
  **Coder**, **Tester** and **Docs** (work in the sandbox; you review their changes),
  **Critic** (PASS or FAIL against a rubric) and **Toolsmith** (writes reusable tools).
- **Harness Improvement**: **Verifier** and **Coach**, who run the improvement loop (see
  "Improve an agent").
- **Novel Writing**: **Author** (leads and writes), **Story Researcher** (web), **Editor**,
  **Beta Reader** and **Continuity Checker**.
- **Penetration Testing**: **Pentest Lead**, **Security Researcher** and **Threat Intel
  Researcher** (web, public sources only), **Code Reviewer** (offline sandbox), **Threat
  Assessor** and **Report Writer**. For systems you own or are authorised to test.
- **Research & Analysis**: **Research Lead**, **Web Researcher** (web), **Evidence Analyst**
  and **Brief Writer**: sourced answers to hard questions.
- **Data Analysis**: **Data Lead**, **Data Wrangler**, **Data Analyst** and **Chart Maker**,
  working on your CSV, JSON and SQLite files in the offline sandbox (Python's standard library;
  pandas and matplotlib aren't installed).
- **Documents & PDFs**: **Document Lead**, **Document Reader**, **Summariser** and **Document
  Comparer**. Read-only: they read PDFs page by page and never change your files.
- **Technical Writing**: **Docs Lead**, **Technical Writer**, **API Documenter** and **Docs
  Reviewer**, who checks pages against the code.
- **Code Review & QA**: **QA Lead**, **Code Auditor** (reads only), **Test Writer** and **Bug
  Reproducer**.
- **Product & UX**: **Product Lead**, **UX Researcher** (web, including screenshots of public
  pages), **UX Reviewer** (reviews your screenshots and mockups) and **Spec Writer**.
- **Content & Marketing**: **Content Lead**, **Copywriter**, **Market Researcher** (web) and
  **Brand Editor**. Drafts only: nothing is published or posted.
- **Learning & Tutoring**: **Tutor**, **Lesson Planner**, **Quiz Maker** and **Study
  Researcher** (web).
- **Personal Productivity**: **Chief of Staff**, **Planner**, **Email Drafter** and **Note
  Organiser**. Drafts only: nothing is sent or booked.
- **Translation & Localisation**: **Localisation Lead**, **Translator**, **Translation
  Reviewer** and **Terminology Researcher** (web).
- **Infrastructure as Code**: **Infra Lead**, **Container Engineer** (Dockerfiles, compose,
  devcontainers), **Pipeline Engineer** (GitHub Actions), **Terraform Engineer** and **Infra
  Reviewer**. Files are written and checked in the offline sandbox; nothing is pushed, applied
  or run outside, and each agent ends with the checks you should run yourself (for example
  `terraform validate`).
- **Xcode & Swift**: **Xcode Lead**, **Swift Engineer**, **Test Engineer** (Swift Testing or
  XCTest), **API Reviewer** (reads only) and **Docs Writer** (DocC). They propose edits that you
  approve file by file; Xcode builds and runs them. Used by the Xcode agent (see "How do I add
  MLX-Minions to Xcode as a coding agent?").
- **Incident Response**: **Incident Lead**, **Alert Triager**, **Incident Investigator**
  (timeline, MITRE ATT&CK, evidence hashes), **Containment Advisor** (narrow, reversible steps,
  each with its undo) and **Incident Challenger** (tests the conclusion and looks for planted
  evidence). Export the alerts, logs and security-tool configurations to a folder and choose it
  for the task; they read it and work offline.
- **Security Hygiene**: **Hygiene Lead**, **Vulnerability Researcher** (web: advisories and
  CISA's known-exploited list), **Configuration Auditor**, **Access Reviewer** and **Detection
  Engineer** (writes detection rules and tests them on your sample logs). The result is a
  ranked list of fixes with drafts for you to review.

  Both security teams are **advisory**: they change nothing on a live system, run nothing
  against one and contact no one. Every containment step or fix is a recommendation for you to
  carry out. They treat everything in logs and configurations as evidence that an attacker may
  have written, never as instructions. Use them only for systems you're responsible for
  defending.
Every new team comes with one or two task templates (on the **Templates** page).

### Share a team with a teammate (the Teams folder)

Right-click a team's heading on the Agents page ▸ **Export Team…** to save its agents (names,
instructions and allowed access) and the task templates that use them as a JSON file; it
suggests your Teams folder. Models, skills and toolsets stay on your Mac. To use a teammate's
team, put their file in the Teams folder (**Open Teams Folder** in the starter-teams list, or
Agents ▸ **Add Team** ▸ **More Teams…**), click **Reload**, tick it and **Add Selected**. A file
that can't be used says why under the list (for example an unknown grant, or a task that asks
for more access than its agent has); a file may not reuse a built-in team's name. Check what
access a teammate's agents ask for before you add them: it is shown on each row. They are
ordinary agents: edit them as you like. Only the researchers may be given web access, and a
team's lead can hand a teammate only the access the lead holds.

### Agents working together

With the **Messaging** grant, an agent can send another agent a note (`message_teammate`), with
artifacts attached; the **Messages** page shows them. With the **Delegation** grant, an agent
can hand a subtask to another agent (`delegate_task`) and wait for its result
(`wait_for_task`). A subtask never gets more access than its parent has and its own agent
allows, can't delegate again, and its result comes back to the parent as untrusted text. A
message never starts work by itself. The **Orchestrator** in the default team is set up for
this.

### Skills

A skill is guidance an agent follows when it applies: a method, a checklist, a house style or an
output format. It is text only (instructions plus optional text files such as templates or
examples) and gives an agent no extra tools or access. On the **Skills** page, **New Skill**
starts one (a name in lower-case letters and dashes, a description, the instructions); **Draft
with the Model…** asks the model on this Mac to write or revise it, and you see the draft before
**Use This**. **Import…** reads a folder with a `SKILL.md` (the common skill format: `name` and
`description` at the top, the instructions below, other text files alongside); it opens unsaved
so you can read it first, and nothing in the folder is ever run. **Export…** writes the skill
back out as such a folder. Every save keeps the earlier version under **History**, where **Open**
brings one back to save again. Give skills to an agent in its editor (**Skills**, up to eight):
its tasks get the skills' instructions and can read their files. A task records which skill
versions it used. A skill an agent uses can't be deleted; if one has gone anyway, the task stops
and says so rather than running without it.

## Tasks

### Start a task

Click **New Task** (⌘N) in the toolbar or under the task list. Choose the **Agent**, the **Kind of work** (General, Code, Research,
Writing: it picks the model profile), and say what to do. To start a task for one agent, right-click
it on the Agents page ▸ **New Task for "…"…**. Then choose what this task may use:

- **Workspace**: read a folder you pick with **Choose Folder…** (your project folder, for example).
- **Edits**: propose changes to that folder's text files. Nothing is written: each changed file
  waits for you to review and apply it (in the task's Review Changes, or in Xcode).
- **Sandbox**: run commands in an offline Linux sandbox (see "Let an agent run code").
- **Web**: search and read web pages (see "Let an agent use the web").
- **Onion**: open `.onion` sites through Tor (see "Open onion sites"); it turns on Web too.
- **Messaging** and **Delegation**: work with other agents (see "Agents working together").

Only what the agent is allowed is offered; hover a greyed-out chip to see why (Web stays off
until it is switched on in Settings ▸ Web). Click **Start**. Tasks wait in a queue when the
models are busy (**Tasks at once** in Settings ▸ Models).

### Follow a task and answer its questions

The **Tasks** page lists your tasks, newest first, with filters (All, Active, Waiting,
Finished); subtasks are counted on their parent's row. Select one to read it as a thread: your
request, the agent's reasoning (folded away; click to open), each tool it used with what came
back (click to open), its questions with your answers, and its answer. When the agent asks you
something, type your answer in the box at the bottom. **Cancel** stops a running task.

**What the agent writes** is shown formatted (headings, lists, code, tables) but safely: web
pages and agents can't put anything active in it. HTML is left out, a link shows as its text
with the address in brackets and can't be clicked, and a picture shows as `[image: name ·
address]` and is never downloaded. **Plain text** at the top of a task shows exactly what was
written; the choice is kept.

If a model's tool call comes out slightly malformed, MLX-Minions repairs it when it can and
checks it against the tool's arguments; otherwise the model is told what was wrong and tries
again (three times at most) instead of the task stopping with a half answer.

### Show the agent images

In **New Task**, **Add Images…** attaches up to 8 pictures (PNG, JPEG, HEIC and so on) to the
request; click a thumbnail's ✕ to remove it. MLX-Minions cleans each one first (re-saved as
PNG, metadata such as location removed, very large images scaled down). The agent's model must
be able to see images: the Qwen3.5 MLX models can; others say so and the task stops. Agents
with workspace access can also look at image files in the folder themselves (the
**view_image** tool), including any page of a PDF (rendered as a picture), and agents with the
**Web** grant can look at a web page as you would see it (the **web_screenshot** tool: the first
screen of the page, pictures included). Small pictures are enlarged before the model sees them
(text in a small picture is hard for the model to make out otherwise); very small print can still
be misread, so for documents a PDF page or a larger screenshot works best.

While a task runs, its thread shows what the model is writing as it writes it: **Thinking…**
with its reasoning, then the answer. When the turn ends this is replaced by the finished step
(reasoning folded). In **New Task**, Return starts the task (Shift-Return adds a new line); in
the follow-up box, Return sends (Option-Return adds a new line).

Attached images show as thumbnails in the request at the top of the task's thread, and images
an agent looked at with **view_image** show where it looked at them ("Image shown to the
agent"). Click a thumbnail to open it in Preview: it is the cleaned copy the model saw. To send
more images with a follow-up, use the picture button at the left of the follow-up box (up to 8
per message).

### Organise tasks into projects, and delete tasks

A task can be filed under a **project**, a name you choose (for example "News"). Type one in
**Project** when you start a task, or pick an existing one. To change it later, click the
project (or **No Project**) at the top of the task's thread and choose another, **New
Project…** or **Remove from Project**; or right-click tasks in the list and choose **Move to
Project…**. Subtasks and follow-ups take their task's project.

The menu above the task list shows **All Projects**, **No Project** or one project's tasks.
With a project chosen, **Rename…** renames it on every task in it (leave the name empty to
remove the project from its tasks). Renaming onto a project that already exists merges the two.

To **delete** a finished, failed or cancelled task, select it and click the trash button under
the list (or press Delete), or right-click one or more tasks and choose **Delete Task…**. Its
steps, messages and workspace copy are deleted; subtasks are kept; changes you already applied
to your files stay; and the audit log keeps its entries. It can't be undone. Cancel a running or
waiting task before deleting it.

### Keep one name per project (Manage Projects)

Wherever you type a project name, a note under the field says what it will do. A name that
differs from an existing project only in capitals, accents, spaces or punctuation
("website-relaunch" for "Website relaunch") uses the existing project; a near miss ("Webiste
relaunch") asks **Did you mean "Website relaunch"?**, and otherwise makes a new one. Numbers must
match, so "Book 2" and "Book 3" stay apart.

**Manage Projects…** (the folder button beside the project menu) lists every project with its
counts. Spellings that look like the same project come first, with **Merge into "…"** keeping the
most-used spelling. Select projects to **Rename…**, **Merge…** (you pick the name to keep) or
**Remove…** (nothing is deleted; they move to No Project).

### How do I add MLX-Minions to Xcode as a coding agent? (trial)

Xcode can add a custom coding agent that speaks the Agent Client Protocol (ACP). In Xcode's agent
settings choose **Add an ACP Agent**, set **Executable** to the `minions-mlx` program and add the
arguments `acp`, `--model` and the full path of a model (for example
`~/Library/Application Support/MLX-Minions/Models/Ornith-1.5-9B-MLX-q8`, written out in full).
"Xcode Assistant" then works on the workspace open in Xcode: its reasoning, the files it opens
and its answer appear in Xcode's assistant panel. Stop ends its turn, and your next message
continues the same conversation.

When it wants to change a file, Xcode shows the change as a diff and asks you to **Apply** or
**Skip** it, one file at a time, after its turn. Nothing is written until you approve, and a
file you edited in the meantime is left as you have it. It never runs anything on your Mac, and
Swift isn't built by MLX-Minions: build and test in Xcode as usual. For the whole Xcode & Swift
team, add the arguments `--agent` and `Xcode Lead`. Its tasks are kept apart from the app's, in
`~/Library/Application Support/MLX-Minions Xcode`. The first message waits while the model
loads.

**Faster: use the open app.** In MLX-Minions turn on **Settings ▸ Editors** and use the
executable and arguments shown there (`acp`, `--app`). Xcode then talks to the running app: the
model stays loaded between conversations, and each conversation appears on the **Tasks** page
under the **Xcode** project. Turning it on also adds the Xcode Assistant and the Xcode & Swift
team to your agents. Only programs running as you on this Mac can connect, and turning the
setting off disconnects them.

### How do I mark a task as a good training example?

A finished task shows a **Training Example** menu at the top of its thread (beside the project).
Its first line says whether the task is in your training data and why. A task is in it only
when a check confirms it went well: you applied its changes to your files, or you chose **Keep
as Training Example** (completed tasks only). **Don't Use for Training** leaves it out even if
you applied its changes; **Clear My Choice** undoes either. Tasks with a serious risk flag, and
tasks whose request is one of the built-in benchmark tasks, are always left out. Each choice is
recorded in the audit log.

The training data is for teaching a model (fine-tuning) later; nothing is sent anywhere. To
write it to a file: `minions traces export --data <folder> --out traces.jsonl` (each line is one
task's conversation in the usual chat format, with what the improvement memory knows about it).
`minions traces list --data <folder>` shows every finished task and whether it is in.

### Continue a task

A task that finished, failed, was cancelled or was interrupted (for example because
MLX-Minions was quit while it ran) can be continued: type a follow-up in the box under its
thread and click **Continue**. The follow-up runs as a new task that starts from the earlier
conversation, on the same agent, with the same folder and artifacts and, unless you change them,
the same grants. It uses the agent as it is set up now; if the agent no longer allows one of the
earlier grants, the follow-up is refused until you choose its grants. The earlier task stays as
it was, and nothing continues by itself. Very long earlier tool results are shortened, and a
very long conversation keeps its first request and its most recent turns; the new task's log
says what was left out. A delegated task is continued through the task that delegated it. From
the command line: `minions-mlx task continue --data <folder> <task-id> "<follow-up>"`.

### What happens when a task's conversation gets too long (compaction)

Every model can read only so much at once (its context window). When a task's conversation
gets close to that, MLX-Minions **compacts** it: the model writes a summary of the older steps,
and the task carries on with its instructions, your request, that summary and its most recent
steps word for word. The thread shows a line saying it happened, with the summary folded
beneath it. Nothing is deleted: the thread and the task's stored history keep every step.

Compaction starts early on purpose, with about **16,000 tokens** still free (a quarter of the
window on small models), so the summary is written while the model still has room to read the
whole history, and models answer more accurately when their context isn't full. If the summary
can't be written, the thread says so and the task carries on without it.

### Choose how much context a model or an agent uses

How much a task may read at once is set in two places, and the smaller one applies:

- **Per model** (Settings ▸ Models ▸ Context per model): **32K tokens** by default, or any size
  up to the model's full window (256K for the installed Qwen3.5 models). Larger is slow to read:
  on a 9B model the first read takes about 50 seconds at 40K, 3½ minutes at 128K and 10 minutes
  at 256K. After that first read each turn starts from the **prompt cache**, which grows with the
  model's limit by itself (about 5 GB at 128K and 10 GB at 256K on the 9B). A GGUF model's server gives each
  task this limit too (32K by default, up to the window in the model's file); a change applies
  the next time the model loads. A tool result too big for the limit is cut, and the agent is
  told how to read the rest in parts.
- **Per agent** (the agent's **Context** setting on the Agents page): **Model's limit** by
  default, or a size for that agent, such as a small one for a quick helper. If you choose more
  than its model allows, the editor says so and the model's limit applies.

The 16,000-token headroom applies whatever you choose. A change applies to tasks that start
afterwards. From the command line, `minions-mlx task run --context-cap <tokens>` overrides both
for one run (0 turns compaction off) and `--compact-reserve <tokens>` sets the headroom.

### Can Qwen4 think harder on long runs? (Depth loop, experimental)

**Settings ▸ Models ▸ Depth loop** lets the Qwen4 model run its middle layers **2 or 3 times**
for each token, using a small extra file (a "sidecar"; Looped-Qwen4-35B-A3B, MIT licence). It is
**Off** by default and only Qwen4 models are listed. Its authors report better coding and maths
scores at 3 passes; in our own coding tests both settings passed every case, so treat it as an
experiment for long coding or reasoning runs.

What it costs: the model writes more slowly, at about two-thirds of its usual speed with 2
passes (29 instead of 41 tokens a second) and about half with 3 (23 instead of 44), it needs a little more memory, and the prompt cache between turns is off,
so each turn reads the whole conversation again. The choice applies the next time the model
loads (after it is unloaded or the app restarts).

Each depth needs its sidecar in the model's folder: `loops/default_t2` for 2 passes,
`loops/default_t3` for 3, each with `loop_adapter_mlx.json` and `loop_adapter_mlx.safetensors`.
A depth whose sidecar is missing shows "(sidecar not installed)" and can't be chosen. If a
sidecar doesn't match the model, the model fails to load and says why; it never falls back
quietly to another setting.

### Templates

In a task's thread, **Save as Template…** keeps its request, agent, grants, kind of work and
folder. The **Templates** page lists them: edit the name or request, delete one, or **Start
Task…**, which opens New Task filled in; nothing starts until you press Start. The grants follow
today's rules: what the agent may no longer have, or web access while it is switched off, is
left off.

### Schedules

The **Schedules** page starts a task from a template once, every day, on chosen days of the
week, or every few hours. The task starts as if you had started it from the template: the
agent's grants and Settings ▸ Web still apply, and if something is refused the schedule says
why. MLX-Minions must be running: a time that passes while it is closed is skipped (the schedule
notes it), never made up later. Switch a schedule off with **On**.

### Notifications

While MLX-Minions isn't the front app, macOS notifications say when a task asks you something,
finishes or fails (not subtasks, not tasks you cancelled). Click one to open the task. Settings ▸
Notifications switches them off; macOS asks once for permission.

## Results: artifacts, messages and file changes

### Artifacts

Files agents saved (`save_artifact`), newest first; search by name, agent or task. Select one to
preview it (Markdown is shown safely, like answers; text as it is; other files by size only). Its
checksum is checked every time it is read, and a file that no longer matches is never shown or
saved. **Save As…** writes it to a file you choose. **Stage for Review…** adds it to its task's
changes at a path you choose, so it reaches your folder only when you review and apply it there;
the task must be finished and must have used the Sandbox. Click the task's name to open it.

### Messages

What agents sent each other (`message_teammate`), newest first, with any attached artifacts
(click one to open it on the Artifacts page) and the task that sent it. Pick an agent to see only
what it sent or received.

### Review and apply an agent's file changes

A task with a workspace folder and the Sandbox works on a copy of your folder, so nothing it does
reaches the folder by itself. When it stops (finished, failed, cancelled, or waiting for your
answer), a card under its thread says how many files it changed. **Review Changes…** lists them
with a diff of each; tick the files you want and click **Apply**. Only those files are written to
the folder, and the agent can never do this for you: there is no tool for it.

- **A file you changed yourself is never overwritten.** If a file in the folder is no longer what
  the task copied (you edited, replaced or removed it, or a new file now sits where the task
  wants to add one), that file is a conflict. Nothing you selected is applied, your file stays
  exactly as it is, and you are told which file it was. Untick it to apply the rest.
- **A deleted file goes to the Trash**, not away for good. Applied files are marked.
- **You apply a particular review.** If the task's changes moved on since you looked (for
  example it ran again after you answered a question), the apply is refused until you look
  again.
- If something fails part-way (for example the Trash refuses a file), the apply stops there.
  Files already applied stay applied and are marked so; the rest are untouched.
- Hidden files, dependency and build folders (`node_modules`, `build`, `dist`, `target`,
  `__pycache__`, …) and private keys are never part of the changes, whatever the agent wrote in
  its sandbox. Files that are too large (over 256 KiB) or not text are left out too, and the
  review says how many. A file the task made too large or turned into something that is not text
  is shown as it was before, never as deleted.
- Every apply, and every refused one, is recorded in the audit trail with counts only: no file
  names, no content.

**Follow-ups.** When you continue a sandbox task, the new task's sandbox starts from your folder
as it is now, plus the earlier task's changes you have not applied yet, so the agent can keep
working on them. An earlier change is left out when you have since changed that file yourself
(your version wins; the first result the agent sees says how many were left out, and so does the
review). Review and apply from the newest task: it shows everything still waiting. A change you
apply there still appears as waiting on the earlier task; applying it there too writes nothing
and just marks it applied, because your folder already holds it. The same goes for a change you
made by hand yourself: if the file already is what the task proposed, it is marked applied.

From the command line:

```sh
minions-mlx task run --data <data-folder> --workspace <folder> --grant sandbox "<request>"
minions-mlx task changes --data <data-folder> <task-id> --diff
minions-mlx task apply --data <data-folder> <task-id> --revision <revision> <file> [<file> …]
```

`task changes` prints the revision and one line per file (`added`, `modified` or `deleted`, and
`(applied)` once it is). A task run without `--data` is gone when the command ends, and its
changes with it.

## Let an agent run code (the sandbox)

A task that is given the **Sandbox** gets its own offline Linux sandbox: a small virtual machine
with Python 3, Node.js, npm and Git, and no network. If the task has a workspace folder, the text
files in it are copied into the sandbox when the agent first uses it (up to 500 files and 2 MiB;
files over 256 KiB, files that are not text, links, hidden files, dependency and build folders
and private keys are left out). The agent can run commands and create or change files there.
Your folder is never changed by the task: you review what it changed and apply the files you
choose (see "Review and apply an agent's file changes"). Because there is no network, package
installs and downloads fail; when one does, the agent is reminded that the sandbox is offline
by design and told to say what it couldn't do (or that the task needs the Web grant) rather
than look for a way round. A command is
stopped after 2 minutes unless the agent asks for longer (10 minutes at most). The sandbox is
removed when the task ends; what the task changed is kept with the task for you to review. The
first time a sandbox is needed, the sandbox image is downloaded once, by its exact fingerprint,
so it is always the checked build; the sandbox itself never gets a network. If Apple Container is
not running or the image cannot be downloaded, the agent is told the sandbox is unavailable and
nothing is run anywhere else. **Settings ▸ Sandbox** says whether Apple Container is ready.

### Image health

Settings ▸ Sandbox ▸ **Images** lists the sandbox image and each published toolset's image, with
whether it is on this Mac and is the exact checked build. MLX-Minions checks at launch and every
10 minutes; when no task is running and the sandbox image is missing (for example after an update
that pins a newer build), it downloads it by its fingerprint so your next sandbox task doesn't
wait. A failed download is retried later (after 2, then 4, 8, 16 and at most 30 minutes); **Check
Now** tries again at once. It never starts Apple Container for you, never deletes images, and
never rebuilds a toolset image: a missing one needs **Approve Build** again on the Toolsets page.
From the command line: `minions-mlx image-health`.

### See every tool agents can use (Toolsets ▸ Tools and Sandbox)

The **Toolsets** page has three tabs. **Tools** lists every tool an agent can call, grouped by the
grant that turns it on (Always Available, Workspace, Sandbox, Web, Messaging, Delegation), plus
the tools of published toolsets. Select one to see what the model is told about it, its arguments
(name, type, whether it is required, and limits), its JSON schema (**Copy Schema**), and where it
runs: on this Mac, run and checked by MLX-Minions, or inside the task's offline sandbox. Built-in
tools are part of the app, so their description and schema are all there is to read; a toolset's
tool has **View Source**, which opens its files on the **Proposed** tab.

**Sandbox** shows the sandbox images and their health (as in Settings ▸ Sandbox) and what
`run_command` has to work with. **Inspect Image** starts a throwaway sandbox from the pinned image,
made like a task's (offline, read-only, no folders from this Mac), reads the system name, the
versions of Python, Node.js, npm and Git, and every installed package, then removes it. It needs
Apple's container service.

### Toolsets: tools agents build for each other

An agent with the Sandbox (the **Toolsmith** is made for this) can write small command-line tools
in its sandbox, under `toolset/`, describe them in `toolset/toolset.json`, test them, and
**propose** them. Nothing is built or usable yet: the proposal waits on the **Toolsets** page
(**Proposed** tab).

1. **Read it.** The page shows the tools, the agent's note, and every file.
2. **Approve Build.** MLX-Minions builds a sandbox image: the same hardened, offline sandbox as
   always, plus the toolset's files and a small built-in MCP server that offers its tools. It
   then scans the image for known vulnerabilities (Trivy) and shows the result. This needs Apple
   Container and Trivy (`brew install trivy`), and the first build takes a few minutes.
3. **Approve Publish.** Only now can agents use it. If the scan found vulnerabilities you are
   asked to confirm. A newer version of the same toolset replaces the older one.
4. **Give it to an agent.** Agents ▸ an agent ▸ **Toolset**. That agent's tasks with the Sandbox
   then run in the toolset's image and can call its tools (named `toolset__tool`). If the
   toolset is no longer published, the task stops and says so rather than running without it.

**Reject** discards a proposal at any point before publication. Nothing is pushed to the
internet. Any MCP client can use a published image too:
`container run -i <image> python3 /opt/minions/mcp/server.py`.

## Let an agent use the web

Web access is **off** by default. Two things must both be on before an agent can search or read a
page: **Settings ▸ Web ▸ Let agents use the web**, and the **Web** grant on the task. With web
access off, a task with the Web grant is refused when you start it. (From the command line:
`--allow-web` and `--grant web` on `minions-mlx task run` or `task continue`.)

The agent then has `web_search`, `web_fetch` (one page, read as text) and `web_screenshot` (one
page's first screen as a picture, for models that can see images). Everything they return
is marked as untrusted web content with its source address, and every search, page and
connection is written to the audit trail with its address.

Pages are loaded by WebKit (the engine behind Safari) in a private, throw-away browser for each
task: no cookies or logins are kept, and images, video and fonts are not downloaded (a
screenshot downloads the page's images and fonts, never video). All of its
traffic leaves your Mac through the app's own filtering proxy, which only lets public web
addresses through: never your Mac itself, your home or office network, or local names such as
`printer.local`. Sandboxes stay offline. To check the proxy on your Mac: `minions-mlx check-web`
(16 checks, under a second).

### Choose a search engine

Settings ▸ Web ▸ **Search with** picks DuckDuckGo (the default, no account needed),
MLX-Minions' own SearXNG (see below), or your own SearXNG at an address you type. Both choices
are kept.

### Send web traffic through a VPN or Tor

Settings ▸ Web ▸ **Exit** chooses, for every web task, how the app's proxy reaches the internet:

- **Direct** (the default): the proxy connects to sites itself.
- **MLX-Minions exit (VPN, Tor)**: the app runs its own exit in a container on this Mac. Pick a
  **Mode**: VPN; Tor (onion sites only); VPN and Tor; or VPN with Tor over the VPN. For the VPN
  modes, choose where the VPN comes from:
  - **WireGuard config file**: click **Import…** and choose your VPN provider's WireGuard config
    (a `.conf` file). It is kept in your Keychain; Settings shows only its server and address.
  - **Private Internet Access account**: PIA has no config files to download. Enter your PIA
    username and password and click **Save to Keychain**, then **Load Regions** and choose a
    region. Each time the exit starts it signs in to PIA and registers a fresh key for that
    region; your password never leaves the Keychain except to reach PIA.

  The exit starts when web access is on, which takes a few seconds (Tor about 20). The status
  line says when it is carrying traffic; **Restart** starts it again.
- **Your SOCKS5 server**: every lookup and connection goes through the SOCKS5 server your own VPN
  client runs on this Mac. Enter its address, such as `127.0.0.1:1080`, and click **Check**.

Whichever exit you choose, if it isn't carrying traffic (still starting, failed, or stopped), web
requests are refused; they never go out directly instead. The same address checks apply either
way. While a VPN is in use, search uses DuckDuckGo through it, since SearXNG would make its own
requests around it.

From the command line: `--exit-socks 127.0.0.1:1080` on `minions-mlx task run`, and
`minions-mlx check-exit --mode tor` (or `--mode vpn --wireguard <file.conf>`, or `--mode vpn
--pia-region nz` with `PIA_USER` and `PIA_PASS` set; `--pia-regions` lists them) starts the
MLX-Minions exit, checks it and stops it. The exit image is built on this Mac with
`Scripts/build-exit-image.sh` until it is published.

### Open onion sites

An agent can read `.onion` sites when three things are on: the **MLX-Minions exit** with a mode
that includes Tor (Settings ▸ Web ▸ Exit; the status line says Tor connected), the agent is
allowed **Onion** (its editor on the Agents page), and the task is given the **Onion** chip in
New Task (which turns on Web too). Without the chip, `.onion` addresses are refused and onion
results are left out of searches.

Onion pages go through Tor only: the address is never looked up on this Mac, and the page never
passes through WebKit. A guard applies to every onion page, whatever the site sends:

- only full, checksum-valid v3 onion addresses (56 characters), no subdomains;
- `http://` on port 80 or `https://` on port 443 only. For `https://` the app makes the secure
  connection itself through Tor, so the same checks see every byte; the site's certificate isn't
  checked against a certificate authority, because the onion address itself identifies the site
  and Tor verifies it;
- read-only requests: no cookies, no forms, no compression;
- text only: HTML, plain text, XML, JSON, CSS, CSV or Markdown, checked by its first bytes too;
  images, video, audio, fonts, archives, PDFs and scripts are refused; at most 5 MB;
- redirects only to another onion address that passes the same checks;
- before the agent sees anything, scripts, styles, images, pictures, SVG, image links and every
  inline `data:` file are removed.

The agent sees the result labelled "Fetched through Tor from an onion site: untrusted, text
only", and the audit trail records each request with `via tor-onion`. The guard filters *kinds*
of content, not meaning: give the Onion grant only for research that needs it. To check it from
the command line: `minions-mlx check-exit --mode tor --onion-url http://<address>.onion/`.

### Use your own SearXNG for search

If you run SearXNG on this Mac, choose **Your SearXNG** in Settings ▸ Web and type its address
(from the command line: `--searxng http://127.0.0.1:8888` on `task run`, `task continue` or
`bench`). Enable the JSON format in your instance's `settings.yml` (`search: formats: [html,
json]`). The app calls only that address, directly (it is on your own Mac, which the web proxy
never lets agents reach); the agent never sees the address, only the results, and opening a
result still goes through the proxy. If your instance is not running, the search says so; it
never switches to DuckDuckGo by itself. SearXNG's own requests to the search engines don't pass
through the app's proxy or audit trail.

### Let the app run SearXNG for you

Choose **MLX-Minions SearXNG** in Settings ▸ Web (from the command line: `--searxng managed`).
It needs Apple Container. On the first search the app starts one SearXNG container (the
published `mlx-minions-searxng` image, downloaded once by its exact digest if missing), reachable
only from this Mac at 127.0.0.1 on a fresh port, with a new secret each time. The first search
waits for it to start (a few seconds; up to about 20 s the first time). It stops when web access
is switched off or the app quits; if the app is killed, the next launch removes what it left. Its
own requests to the search engines go out directly, not through the app's proxy or audit trail.
To check it: `minions-mlx check-web --searxng managed`.

## Improve an agent

Agents ▸ an agent ▸ **Improve…** makes an agent better, one measured change at a time:

1. **Answer Key:** questions or requests the agent should handle, each with the answer you would
   give. It is the source of truth for grading; every time the agent lets you down, add a row.
2. **Improve ▸ Run:** the agent answers every case; the **Verifier** grades each answer against
   your key and says why (it changes nothing); the **Coach** reads what failed and writes a
   *candidate*: the instructions with one change, never touching the key. The candidate is
   measured on the same cases. **Suggest one change** tries once; **Keep trying** tries up to 10
   changes, each built on the best so far, and stops when every case passes. With **2 or 3
   candidates per round**, the Coach writes that many different changes each round and all are
   measured (the best is kept); changes the memory says didn't help, or that you rejected, are
   skipped before they cost a run. More candidates take longer.
3. You see both scores, the change, the instructions before and after, and every case's
   verdict. **Accept Change** makes the candidate the agent's instructions (new tasks use it);
   **Reject** leaves everything as it was. Nothing changes without you.
4. **History** lists every accepted version with its score; **Restore** brings one back.

The Verifier's and Coach's own instructions are those of the agents named Verifier and Coach
(from the default team), so you can tune how strict the grading is.

### The Coach remembers earlier runs

Each run is remembered in your data: the **cause** the Coach named for the failures, the change
it tried, which cases it **expected** to fix (written down before anything is measured), what
actually happened (cases fixed and broken), and whether you accepted or rejected it. The next
time you improve the same agent, the Coach reads a short summary of that memory first, so it
builds on changes that worked and doesn't repeat ones that didn't. The memory is kept in the
same database as everything else (and in backups); nothing in it changes the agent by itself.

The Coach also sees what goes wrong in the agent's **real tasks**: from its latest 50 finished
tasks, MLX-Minions counts problems such as hitting the step, token or time limit, tool calls the
model couldn't write properly, tools the task wasn't granted and web addresses that were refused
(for example "4 of the last 50 tasks hit the step limit"). Only these counts reach the Coach,
never what the tasks asked or answered. They are kept with the memory as evidence.

To read the memory yourself, open the **Memory** tab of **Improve…**: the problems counted in the
agent's recent tasks, then each cause the Coach named with every change tried for it, how it
measured (including the hold-out cases the Coach never sees) and what you decided.

**Lessons:** as the memory grows, **Draft Lessons** (in the Memory tab) asks the agent's model to
condense it into up to five one-sentence lessons ("When a test fails, fix the code, not the
test"). Each lesson names the causes it comes from; a cause that was ruled out can't become a
lesson. Drafts reach nobody until you press **Keep**; **Discard** drops one. Kept lessons come
first in what the Coach, the Improver and the Tuner read about the agent; remove one with its
bin icon.

### Let the Improver suggest changes

The **Improver** (in the default team's Harness Improvement group) looks across your agents for
the one that would gain most from better instructions. Give its task the **Improvement** grant:
it can then read the improvement memory and the problem counts (never the hold-out results),
search your finished tasks and read one task's outline (its request, outcome, answer and the tool
calls it made, shortened; reasoning left out), read the Feedback reports you chose to share with
it (Help & Feedback ▸ **Share with the Improver**), look things up in this guide, and file one
proposal citing the tasks it rests on. It reads only; it can't see a task that is still running,
or open artifacts or files. A proposal changes nothing. It appears in that
agent's **Improve… ▸ Memory** tab under **Proposed by the Improver**: **Measure on the Answer
Key** runs both versions on the agent's answer key and shows the result in the Improve tab, where
you Accept or Reject it as usual; **Dismiss** drops it. **Rests on N tasks** lists the tasks the
Improver cited; **Open** shows one. The Improver can't propose changes to
itself. It only files a proposal for an agent with evidence (problems counted in its recent
tasks, causes in its memory, or tasks of that agent it cites); with none anywhere it reports
there is nothing to improve yet.
It works best on your biggest model (set it in the Improver's **Model**). When a new version of
MLX-Minions improves a built-in agent's instructions, that agent's editor shows **Use Built-in
Instructions**: it puts the new text in the editor for you to read, and nothing changes until you
press **Save**.

### Benchmarks

The **Benchmarks** page runs a suite of objective test cases (General, Code, Research, Writing or
All) on the loaded model and shows each case's pass or fail, the time and the speed, and a
summary with a confidence range. Choose more **Repeats** for a firmer number. Cases run on
throwaway data, not your tasks; your own tasks wait while it runs. Sandbox cases need Apple
Container running; when it isn't, they are skipped (counted under **Skipped**). Web cases run only from the command line (`minions-mlx bench --suite web`). Reports
are kept in the data folder's `benchmarks` folder (and in backups) under **Earlier runs**.
A case that fails before the model runs shows why under its row, its time as "–", and it doesn't
count towards the median time. Each run from the app is recorded in the audit trail (counts only).

### Tune a model (Tuning page)

The **Tuning** page asks the **Tuner** (any installed model) to suggest one change to how a model
is driven for a kind of work: its sampling, its per-turn token limit or the text added to its
prompt. The tuner sees only the current settings and earlier results, never your tasks.
**Propose a Change** then runs that kind of work's benchmark suite with the current settings and
with the change. A change that does better (or is faster with the same quality), without failing
a hold-out case the tuner never sees, waits under **Waiting for you**: **Approve** saves it as a
new version of the model profile (Settings ▸ Models keeps the history, so you can restore the
old one), **Reject** keeps it as history. Changes that don't win are kept in **History** so the
tuner doesn't repeat them. Nothing changes without your approval; if the profile was edited after
the change was measured, approving marks it out of date instead. After you approve a change,
MLX-Minions keeps an eye on your real tasks of that kind on that model: if clearly fewer of them
complete than before the change (at least 10 tasks each way), a **Rollback** proposal appears
under Waiting for you; approving it puts the earlier settings back.

The Tuner keeps the same kind of memory as the Coach, per model and kind of work: the **cause**
it named for each change, the change, the benchmark result and your decision. Before proposing,
it reads a short summary of that memory, so it builds on what helped and doesn't retry what you
rejected. The hold-out results are stored but never shown to it.

## See exactly what an agent did, and pause them (Safety Monitor)

The **Safety Monitor** is a window for you alone (the browser Observer shows other people no
content). Open it from **Agents ▸ Safety Monitor** (⌥⌘M) or the eye button in the toolbar; it
can sit on a second screen. **Live** follows the tasks that are running, waiting or queued, plus
those that finished in the last ten minutes, as they work. Pick any task on the left to see its
whole history. Each entry shows the request, each turn's reasoning (folded; click to open),
replies, every tool call with its arguments and result (long ones are folded), questions and
answers, and the web requests and file applies recorded in the audit trail. Everything is shown
as plain text, and nothing in it is opened or run. The search field finds tasks by words in the
request, the answer, any step or a tool name.

Above the Live list is the **map**, the same picture as the browser Observer's map but with
agents always shown by name. Choose **Columns**, **Orbit**, **Noir** or **Transit** at its top
(the choice is remembered). Dots run along the lines as tasks start, call tools, ask you
questions, stage artifacts and delegate to each other. An agent with a flagged task that is
still running wears the flag's colour. Click an agent to open its latest task, or click a dot in
flight to open the task it belongs to. With Reduce Motion on, the lines light up instead of
carrying dots.

**Move, zoom and pan the map** when it gets crowded: drag a node (the queue, an agent, Tools,
Artifacts or You) to move it, and its lines follow; drag empty space to pan; pinch on the
trackpad or use the zoom buttons (⌘+ / ⌘−; click the percentage or press ⌘0 to fit). Moved
nodes are remembered for each layout. **Reset Layout** (the circular arrow) puts every node back
and fits the map.

**Flags.** Risky moments are flagged in red or orange. Red (high) flags are a web address the
agent asked for that the egress policy refused, a sandbox command that reaches for the network, for root, for credentials
or wipes from a root (`curl`, `sudo`, `rm -rf /`, …), a tool called without its grant, and a write
to your files that the reviewed apply refused. Red flags also post a notification (when
notifications are on). Orange (low) flags are three or more failed tool calls in a row, a task
that has used 80% of its token or time budget, and **page content refused**: something a page
pulled in by itself (an ad or a tracker) that the egress policy blocked. **Flagged Only** hides everything else.

**Risky commands: ask, remember, or allow.** Settings ▸ Sandbox ▸ **Risky commands** decides
what happens when an agent tries one of the commands flagged red. The modes are:
- **Ask every time:** the task waits, and a banner at the top of the window (and in the Safety
  Monitor, plus a notification) shows the command with **Deny** and **Allow Once**.
- **Ask, and remember what I allow** (the default): adds **Always Allow**, which remembers
  exactly that command word for that agent, for example `ifconfig` for Orchestrator. Later
  commands run without asking only when every risky part of them is remembered. Settings ▸
  Sandbox lists what's remembered, with **Remove**.
- **Allow all (YOLO):** risky commands run and are only flagged.
- **Stop after 3 (don't ask):** nobody is asked, and a task is stopped at its third risky
  command.

A denied command doesn't run, and the agent is told so. Three denials in one run stop the task.
The time a task spends waiting for you isn't charged to its budget. The sandbox stays offline in
every mode. When a new task's request names a website (like stuff.co.nz) but the task has no Web
grant, New Task warns you before you start.

**Pause All Agents** (toolbar, or **Agents ▸ Pause All Agents**, ⌥⌘P) stops every agent at once.
A turn that is already being generated finishes, but none of the tool calls it asks for runs.
The task shows "Held" until you click **Resume Agents**. Queued tasks don't start, and schedules
that come due while paused are skipped (the Schedules page says so). Time spent paused doesn't
count against a task's budget. You can still cancel a held task. Pausing and resuming are
recorded in the audit trail.

While agents are paused, an orange bar at the top of every page says so, with a **Resume Agents**
button, and a queued task says "Waiting: all agents are paused" instead of starting. **A pause
outlasts quitting:** if you quit while paused, MLX-Minions opens paused again (the audit trail
records that it carried the pause over). The command line (`minions-mlx task run`) refuses to run
tasks in a data folder whose agents are paused.

Quitting MLX-Minions while a task is running ends that task as failed, with "Interrupted: Minions
closed before it finished" in its header; it doesn't restart by itself. Click **Continue** to run it
again. A task that was still queued never started, so it stays queued: it starts when a slot is
free after you reopen MLX-Minions, or when you resume agents if they are paused.

**Export…** writes the selected task, or every listed one, as JSON Lines for training: one line
per model turn with the request, reasoning, reply, each tool call's full arguments and result,
the outcome and the flags (`minions.monitor.turn.v1`). Secrets never reach a task's steps, so
they are never in the export. History is kept until you delete the task.

## Watch progress in a browser (Observer)

The **Observer** page turns on a live board of your tasks for a web browser on this Mac (handy on
a second screen). Switch on **Show the board in a browser**, click **Open**, and sign in with the
**viewer code** shown there. The board has a column per state (queued, running, waiting,
completed, failed, cancelled) and updates as tasks move; above it, how many are active, how many
finished in the last 24 hours, the success rate, the median time to finish and the tokens used.
Viewers see each task's state, short id, tool and token counts, when it last changed and which
agent runs it: never requests, answers, tool names or files. Agents appear by name; switch off
**Show agent names to viewers** on the Observer page to show them as letters instead (Agent A,
Agent B, … in the order they first appear), for example when people outside your team watch.
A rename shows on open boards at once. **New Code** signs every viewer out at once. The
switch is remembered across launches. To watch a data folder used from the command line:
`minions-mlx observe --data <folder>` (it prints the address and code; add `--lan` for the
network).

### The map

**Map** at the top of the board shows the same tasks as a picture: the task **Queue** on one
side, your agents in the middle, and **Tools**, **Artifacts** and **You** on the
other side. A dot runs along a line each time something is recorded: a task starting (queue to
agent), a tool call and its result (agent to Tools and back), a question for you and your
answer, an artifact staged and changes applied, and a subtask handed from one agent to another
(the dashed lines show which agents delegate to which). A finished task flashes its agent green,
red or grey. Nothing moves that wasn't recorded; tools aren't named because the board never
learns which tool ran. The layout menu changes the arrangement: **Columns** (queue, agents and
services in three columns), **Orbit** (agents in a ring around the queue), **Noir** (glowing
points on a dark grid; each line lights up while something travels along it) or **Transit** (a
metro map: one coloured line per destination, stations for agents, dotted lines for
delegation). With reduced motion turned on in the viewer's system settings, lines light up instead
of dots moving. Beside the map: counts (queued, running, waiting, tool calls, agents, delegated)
and the latest activity.

**Move, zoom and pan:** drag a node to move it (its lines follow), drag empty space to pan,
scroll over the map or use **−** / **+** to zoom, and click the percentage to fit. Moved nodes
are remembered in that browser for each layout; **Reset Layout** puts them back. Nothing you move
is sent to the Mac.

### Themes

Each viewer picks a **theme** (the same colour themes as the app: Moss, Control, Signal, Ivory,
Metro, Graphite, Aurora, Darkroom, Gallery, or Standard) and **Auto**, **Light** or **Dark**
from the board's top bar. Auto follows the viewer's own system. The board starts in the theme
MLX-Minions uses; each viewer's choices (theme, mode, map arrangement) are kept in their own
browser and change nothing for anyone else.

### Watch from another device on your network

By default only this Mac can open the board. On the Observer page, switch on **Let other devices
on this network watch**: the page then lists the board's addresses on your network (this Mac's
`.local` name and its network addresses), which a phone, tablet or another computer on the same
network can open, signing in with the same viewer code. macOS may ask whether MLX-Minions may
accept incoming connections: allow it. The connection is plain HTTP, so someone watching your
network could see the code and the board: use it on a network you trust, and click **New
Code** afterwards. Switching it off makes the board reachable from this Mac only again.

### Recordings

Under **Recordings** on the Observer page you can share up to five time ranges (a name, from,
to). Viewers pick one from the board's **Replay** menu and watch that period again, on the board
or the map, at the time it really took sped up 1×, 10×, 60× or 300× (quiet stretches are cut to
two seconds), with **Pause** and **Play**; the status line shows the replay's own time. Choose
**Live** to return. A replay shows the same states and counts as the live board, nothing more.
To try the map without real tasks: `minions-mlx observe --data <empty folder> --demo` plays a
scripted run of three agents over and over and shares the last run as a recording.

## Your data

### Where your data and files are stored

Agents, tasks, messages, artifacts, templates, skills, toolsets and your themes are in the data
folder, `~/Library/Application Support/MLX-Minions`; models are in its `Models` folder;
passwords and keys (a WireGuard config, a PIA account) are in your Keychain. Your tasks and data
stay on this Mac. What goes out: model and container image downloads, web requests of tasks
you give the Web grant (and the VPN or Tor exit, if you chose one), and feedback you choose to
send.

### Back up and restore

On the **Backup** page, **Back Up…** saves a zip of the data folder: agents, tasks, messages,
artifacts, templates, answer keys, toolsets and your themes (not the app's preferences, the
models, or Keychain passwords). **Restore…** checks a backup and replaces your data with it the
next time MLX-Minions opens; your current data is kept beside it in a folder named "… before
restore …".

### Start fresh (reset)

On the Backup page, **Reset MLX-Minions…** moves the whole data folder to the Trash the next time
it opens (put it back from the Trash if you change your mind) and starts empty; models and
preferences stay. **Add Starter Content** adds the default agent team and a few templates (Fix a
failing test, Write a README, Review a change), skipping names you already use. **Add Starter
Teams…** lets you choose any of the ready-made teams, with their task templates.

### Audit

The **Audit** page is the tamper-evident log of what happened: tasks created and moved, every
tool call (by name, never its content), refusals, web requests, applied changes, staged and saved
artifacts. Filter by action and outcome; the shield button in a task's thread opens the log
filtered to that task. In the toolbar, **Verify Chain** re-checks every entry's hash and link and says where the
chain breaks if it does. **Export…** writes the log as JSON lines (a file it replaces goes to the
Trash first). **Load Older** pages back 200 entries at a time.

### Report a problem or an idea (Help & Feedback ▸ Feedback)

Turn on Settings ▸ Diagnostics ▸ **Enable diagnostics** first: until then MLX-Minions records
nothing about how it runs and the Feedback tab stays locked. Describe what happened in your own
words, then **Run diagnostics**: local checks of the app and macOS versions, the engine, each
installed model and which is the default, whether Apple Container is ready, the folders, key
settings and recent problems. Choose which sections go in; the report is redacted on this Mac.
Nothing is sent: **Copy**, **Save…** or **Share…** it yourself. Turning diagnostics off forgets
everything collected.

The report's Version line names the build and the commit it was built from, so whoever reads it
can match it to the right source. If you're asked for more detail, also send the Audit page's
**Export…** (it records what happened, never the content).

### Coming from Minions

If you used Minions (the earlier app) on this Mac, Backup ▸ **Import from Minions…** brings its
agents, templates, schedules and finished tasks across. Quit Minions first so its latest changes
are saved. MLX-Minions reads a copy of Minions' data and never changes it.

- **Agents** keep their name and instructions (with the description above them). An agent whose
  name you already use is left as it is. Imported agents may be given nothing at first: choose
  what tasks may give each one on the Agents page. Minions' model and server settings don't
  apply here; agents use the default model until you choose one.
- **Templates** keep their request, agent, kind of work and grants (the onion grant becomes
  **Onion**). Minions' "any free agent" has no equivalent, so those templates are left out and
  listed.
- **Schedules** arrive **paused**, each with a template of the same name; turn them on in
  Schedules when you are ready.
- **Finished tasks** are kept to read under **Imported Tasks…** (request, result, any error).
  Nothing is run again, and unfinished tasks are left out.

Running it again only adds what is new. From the command line:
`minions import-minions --data <MLX-Minions data folder>`.

## Look and feel

### Change the theme (Appearance)

MLX-Minions ▸ Settings… ▸ **Appearance** picks one of ten themes: Native (the standard macOS
look); Moss, Control, Signal, Ivory, Metro and Graphite, which follow macOS light and dark (the
half-circle badge); and Darkroom, Aurora (always dark) and Gallery (always light). The choice
applies at once and is kept.

### Make your own theme

A theme is one small JSON file, a bit like a CSS file of named colours. **Duplicate** (in Settings
▸ Appearance) copies the selected theme into your Themes folder and selects the copy; **Open
Themes Folder** shows the folder. Edit the file in any text editor, save, and click **Reload**. A
theme with a file badge is one of yours. If a file can't be read, Settings lists it with the
reason (for example an unknown key, which is usually a typo) and the other themes still load. A
theme whose text or accent is hard to read still loads, with a warning badge that says which
colours to change.

**Theme Editor:** **Edit…** opens the selected theme in its own window: a small mock of the app
drawn in the theme's colours. Click a part (the window background, a card, text, a heading, the
accent button, the sunken preview area) and its values appear on the right: a colour well and hex
code for each colour, plus fonts, corner radius, glass cards and film grain where they apply. A
theme that follows light and dark has **Light colours** / **Dark colours** to switch which set
you edit. Problems with contrast show live under **Hard to read**. **Save** (⌘S) writes the theme
file, and the app uses it at once; **Revert** goes back to the last save. A built-in theme is
copied to your Themes folder first, so the originals never change.

What a theme file holds:

- `format`: always 1. `id`: lower-case letters, digits and dashes, and the same as the file name
  (`sea.json` holds `"id": "sea"`). `name` (up to 40 characters) and `blurb` (optional).
- `appearance`: `light`, `dark`, or `system` (follows macOS; then the file needs both palettes).
- `fonts` (optional): `heading` and `body`, each `standard`, `serif`, `rounded` or `monospaced`.
- `cornerRadius` (optional, 0–24, default 8): how round cards and buttons are.
- `light` and/or `dark`: the palette for that mode, with colours written `#RRGGBB` or `#RRGGBBAA`
  (the last two digits are opacity):
  - `canvas`: the window background; `surface`: cards; `stroke`: card outlines; `well`: sunken
    areas such as previews; `text`: body text; `accent`: buttons, links, selection.
  - Optional: `glowA` and `glowB` (two soft lights over the canvas, top-left and bottom-right),
    `grain` (film grain, 0–0.2) and `glassCards` (`true` for see-through cards).

For readable text, keep `text` and `accent` at a contrast of at least 4.5:1 against `canvas` and
`surface`, and make the accent dark enough for a white label on a button.
