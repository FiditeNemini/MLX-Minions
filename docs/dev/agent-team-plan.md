# Default agent team, agent-built toolsets and self-improvement (D-043)

Asked for by the user on 22 Nov 2026: a default agent set (orchestrator, coder, tester,
documentation expert) plus agents that let MLX-Minions improve itself; agents can write tools,
have them built into a custom sandbox with an embedded MCP server shared with other agents, and
the user approves the build and the publication. Grounded in Stanford CS329A *Self-Improving AI
Agents* (Autumn 2025 reading list, cs329a.stanford.edu); only the inference-time patterns
apply (no training on this Mac):

| Course pattern (paper) | Where it lands here |
|---|---|
| ReAct loop with tool observations (Yao 2022) | every agent: the existing agent loop |
| Decompose only as needed (ADaPT, Prasad 2024) | Orchestrator: delegate a subtask only when a step fails or is too big |
| Execution feedback as critic (RLEF; CodeMonkeys) | Coder runs tests in the sandbox and retries with the failure; never edits tests to pass |
| Verifiers / weak verifiers, constitutional critique (Cobbe 2021; Constitutional AI) | Critic: checks work against the request and a written rubric, PASS/FAIL with reasons |
| Self-generated tool/skill libraries (AlphaEvolve-style keep-what-works) | Toolsmith writes tools → toolset proposal → user-approved image |
| Evaluator-gated changes, archive of versions (AlphaEvolve, ADAS, AI Scientist cautions) | Improver proposes one change at a time with an evaluation plan; the bench measures; the user accepts; versions kept (model profiles are already versioned, D-036) |

Cautions from the same papers, made rules: the agent being improved never edits its own
evaluator or tests; every change is gated by the user; keep the before/after scores; prefer
held-out checks over the tuned benchmark.

## 1. Default team (slice `agent-team`)

Seven agents, added from Agents ▸ **Add Default Team** (existing names are left alone):
Orchestrator (delegation, messaging, workspace), Coder and Tester and Docs (workspace, sandbox,
messaging), Critic (workspace, messaging), Toolsmith (sandbox, messaging), Improver (workspace,
messaging). Instructions live in `MinionsPresentation/DefaultTeam.swift`; the user edits them
like any agent afterwards. Delegation stays one level (D-016-era rule): the Orchestrator hands
out subtasks; subtasks don't delegate.

## 2. Toolsets (slices `toolsets`, `toolset-runtime`)

- **In the sandbox** the Toolsmith writes `toolset/toolset.json` (name, version, description,
  tools: name, description, JSON input schema, argv command) and the tool files beside it, tests
  them, then calls **`propose_toolset`** (needs `sandbox`). The proposal (manifest + text files,
  bounded) is stored with its task and agent; nothing is built.
- **Toolsets page:** the user reads the manifest and every file, then **Approve Build**: the app
  writes a build context — `FROM` the pinned hardened toolchain image by digest, the toolset
  under `/opt/minions/toolsets/<name>/`, the app's MCP server at `/opt/minions/mcp/server.py` —
  runs `container build`, records the digest, saves the image and scans it with Trivy (0
  findings is the target; the result is shown). **Approve Publish** makes it usable; **Reject**
  removes it. Nothing is pushed to a registry.
- **Grant:** an agent lists the toolset it may use (Agents page); a task of that agent with the
  Sandbox grant runs in the toolset's image (by digest) and is offered its tools
  (`<toolset>__<tool>`). Still offline, no host mounts (ST-001).
- **MCP:** each image carries a stdlib-only Python MCP server (stdio, JSON-RPC 2.0:
  `initialize`, `tools/list`, `tools/call`). The app calls tools through it inside the task's
  sandbox; any MCP client can use the same image (`container run -i <image> python3
  /opt/minions/mcp/server.py`).

## 3. Self-improvement (slice `self-improve`)

Improver writes an **improvement proposal** (target agent or model profile, the change, why, the
expected effect, how to measure) as an artifact; Agents ▸ an agent ▸ the proposal can be
applied by the user as a new profile/instructions version, and the bench (`bench`) is run before
and after. No change applies itself.

Board ids: `agent-team`, `toolsets`, `toolset-runtime`, `self-improve`.
