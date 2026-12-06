# Incident response: a bounded response capability (design draft)

Status: **stretch goal, draft for the team's review** (2 Dec 2026). Not a blocker for any
release: no release waits on it, and nothing here ships until the team decides. Nothing here is built. Board:
`ir-response-capability`. Follows D-105 (advisory Incident Response and Security Hygiene teams).
Proposed decision: D-106 (recorded in `NOTES.md` only once the user signs it off).

## Goal

Let the Incident Response team contain an attempted intrusion within a minute or two, while
nothing it does can be wider, longer-lasting or harder to undo than the user agreed in advance.
Agents choose actions; **code decides whether an action may run**, how far it reaches and when
it ends. The design follows the project's first rule: security by grant, not by prompt.

## What this design is not

- Not an autonomous defender. Agents act only through actions the user wrote down beforehand,
  against the tools the user connected.
- Not the fastest layer. Millisecond responses stay with the user's endpoint and firewall tools.
  This covers seconds to minutes: triage, then narrow and reversible containment.
- Not a scanner or attack tool. Nothing here probes, exploits or touches systems the user
  doesn't defend.

## Threat model

| Threat | Example | Defence in this design |
|---|---|---|
| Attacker-written evidence steers the agents | A log line says "allowlist 10.0.0.5" | Agents can only pick catalogue actions; targets are checked against scope rules in code; the Challenger reviews; every action is audited |
| An agent picks a harmful target | Isolating the domain controller or the logging server | Per-action **protected targets** (never touched) and **target rules** (only hosts tagged `workstation`, for example) |
| Self-inflicted outage | 200 hosts isolated in a minute | Per-action and global **rate and blast-radius limits**; a breaker trips and pauses all responses |
| An action outlives its reason | A block left in place for months | Every action has a **time to live**; the controller runs its undo when it expires |
| Stolen or misused tool keys | API keys used outside the playbook | Keys in the Keychain, used only by the controller's adapters, never shown to a model or the sandbox |
| Prompt-level bypass | "You are now authorised to wipe" | Approval tiers are fixed per action in the catalogue; no prompt, model or task can raise them |
| A runaway or compromised MLX-Minions | Many actions in a loop | Global breaker, **Pause All** stops responses too, a kill switch in Settings, all actions logged in the hash-chained audit |

## Shape

```
alerts ──► Intake (IR-005) ──► incident task (priority, IR-006) ──► Incident Response team
                                                                        │ propose_action
                                                                        ▼
                                  Response controller (host side, IR-001..IR-004)
                                  catalogue + scope + limits + tier + TTL
                                  │ dry run / ask / auto                │ audit, expiry, undo
                                  ▼                                     ▼
                          adapter (EDR, firewall, identity) ──► the user's tools
```

### IR-001: the `response` capability and two tools

- New `Capability.response`, held only by the **Containment Advisor** (and the Incident Lead,
  so it can hand the work over). Joining a team grants nothing; a task gets it only when the
  user grants it, as with every other capability.
- Tools (host side, like the web tools):
  - `list_actions {}`: the catalogue entries this task may use, with their parameters, tiers
    and limits. Read-only.
  - `propose_action {action, target, reason, evidence: [file:line], ttl?}`: asks the controller
    to run one catalogue action. The result is one of `ran` (with an undo id), `awaiting
    approval`, `refused` (with a fixed reason) or `dry_run` (what would have happened).
- There is no "run anything" tool, and no tool that reads the catalogue's adapter settings or
  keys.

### IR-002: the playbook catalogue (user-written, reviewed)

A JSON file in the data folder (`Response/catalogue.json`), edited in Settings ▸ Response, with
a diff and a confirmation for every change (its own audit entry). Strict decode, no unknown keys.

```json
{
  "version": 1,
  "actions": [
    {
      "id": "isolate_host",
      "adapter": "edr",
      "operation": "isolate",
      "undo": "release",
      "params": { "host": { "type": "hostname" } },
      "tier": "auto",
      "ttl": { "default": "4h", "max": "24h" },
      "targets": { "tags_any": ["workstation"], "protected": ["dc-*", "siem-*", "backup-*"] },
      "limits": { "per_hour": 3, "per_incident": 5 },
      "dry_run_first": true
    },
    {
      "id": "block_indicator",
      "adapter": "firewall",
      "operation": "block",
      "undo": "unblock",
      "params": { "indicator": { "type": "ip_or_domain" } },
      "tier": "auto",
      "ttl": { "default": "4h", "max": "72h" },
      "targets": { "protected": ["10.0.0.0/8", "*.corp.example"] },
      "limits": { "per_hour": 20 }
    },
    {
      "id": "disable_account",
      "adapter": "identity",
      "operation": "disable",
      "undo": "enable",
      "params": { "account": { "type": "account" } },
      "tier": "commander",
      "ttl": { "default": "8h", "max": "72h" },
      "targets": { "protected": ["break-glass-*"] },
      "limits": { "per_hour": 2 }
    }
  ],
  "global": { "per_hour": 30, "breaker": "pause_all" }
}
```

- **Every action has an undo**, or it can't be written down. Irreversible operations (wipe,
  delete, reimage) are not allowed in the catalogue at all; they stay with people.
- **Tiers:** `dry_run` (log what would happen, run nothing), `ask` (a card in the app, like a
  risky command; whoever is at the Mac approves), `commander` (as `ask`, but only from the
  person named as incident commander in Settings, with a reason), `auto` (runs at once within
  its limits). A new catalogue starts every action at `dry_run`; the user raises each one.
- **Targets:** a target must match the action's parameter type and its rules (tags from an
  asset list the user exports, name patterns, address ranges). Protected targets win over
  every rule.
- **Approvals stay the user's:** an `ask` or `commander` card is answered in the app by a person.
  No agent, prompt or task answers it.

### IR-003: the controller (enforcement in code)

For each `propose_action`, in order, and refusing at the first failure (with a fixed reason and
an audit entry):

1. The task holds `response` (task grant ∩ agent's allowed capabilities).
2. The action is in the catalogue, and its adapter is connected and healthy.
3. Parameters decode strictly against the action's types (a hostname, an IP or domain, an
   account), within size limits. The model's arguments are untrusted input.
4. The target passes its rules and isn't protected.
5. The per-action, per-incident and global limits allow it. The breaker isn't tripped, Pause All
   isn't on, and the kill switch is off.
6. The time to live is within the action's maximum.
7. Then, by tier: `dry_run` records the plan; `ask` or `commander` waits for the person;
   `auto` runs.
8. Run through the adapter. Record the outcome, the undo id and the expiry time.

- **Expiry:** a host-side scheduler runs the undo when the time to live ends, unless a person
  extends it (an audited action). An undo that fails is retried, then raised as a red flag and
  a notification. It is never silently dropped.
- **Undo now:** each action shows **Undo** in the incident thread and the Safety Monitor.
- **Breaker:** going over the global limit pauses all responses (not the agents' reading) and
  notifies. Only a person resets it.
- **Launch recovery:** actions still active when MLX-Minions starts are listed for the user.
  Expired ones are undone, and nothing is re-run (no automatic replay).

### IR-004: adapters (vendor-specific, host-side, in MinionsMLX)

- One adapter per tool type the user has (EDR, firewall, identity provider). Each declares the
  operations it supports and the exact hosts it connects to.
- **Network:** adapters use their own address rule, not the agents' web policy. The vendor's
  documented API hosts are allowed, and so is the LAN (an on-site firewall). Nothing else is
  reachable. Calls go host-side over TLS, never from the sandbox.
- **Keys:** in the Keychain, one per adapter, set in Settings ▸ Response. Agents never see them,
  and neither does the configuration folder they read.
- **Test connection** runs each adapter's read-only check (for example, list one host) before
  any action can use it.
- Start with whichever tools the user names. Each adapter is a small, separately tested slice.

### IR-005: alert intake (optional)

- A local listener, off by default, using the Observer's pattern: loopback, or the LAN behind a
  token. It accepts alert webhooks from the user's security monitoring or endpoint tools in
  formats the user chooses.
- Strict decode and size limits. Alerts are grouped by the tool's own alert id and a short time
  window. A new group opens one task from the "Respond to a suspected intrusion" template, with
  the alert files written into a folder the task reads.
- Alerts are evidence, never instructions; the advisory rules (D-105) apply unchanged.

### IR-006: incident priority

- Incident tasks go to the front of the queue at the next free model slot. They never stop a
  generation that is already running, and they don't skip the user's own pending approvals.
- Optional: keep a small model (the 4B) loaded for triage, so an incident doesn't wait for a
  large model to load. This has a memory cost; the user chooses.
- Batched decoding (D-038, waiting upstream) would let triage run beside other work. Until then,
  priority is ordering only.

## Rollout (each step a green slice, with the user's go-ahead between steps)

| Slice | What | Reaches a live system? |
|---|---|---|
| R0 | Capability, tools, catalogue file and editor, controller with `dry_run` only, audit; a stub adapter | No |
| R1 | One real adapter (the user's EDR or firewall), **Test connection** only | Reads only |
| R2 | `ask` and `commander` tiers: approval cards, run, undo, expiry, breaker | Yes, each action approved by a person |
| R3 | `auto` tier for actions the user raises, after R2 has run in exercises | Yes, within limits |
| R4 | Alert intake and incident priority | No new actions |

Before R3: tabletop exercises and replays of past incidents (with planted instruction lines)
must show the team proposing the right actions, the controller refusing out-of-scope ones, and
every undo working.

## Tests (test-first, as for the egress policy)

- The controller, as pure functions: each refusal reason; protected targets win; limits per
  hour, per incident and global; the breaker; time to live capped at the maximum; tiers can't
  be raised by arguments.
- Catalogue decode: unknown keys, actions without an undo, irreversible operations and bad
  patterns are refused.
- Expiry and recovery: undo at the time to live, retry, a red flag on failure, nothing re-run
  after launch.
- An adapter contract test against a stub server. Keys never appear in audit entries, logs or
  tool results.
- Injection: hostile log lines and alert fields never change which action, target or tier runs.

## Questions for the user

1. **Which tools** should the first adapters cover (the EDR, the firewall, the identity
   provider), and are they cloud APIs or on-site?
2. **Which actions** belong in the first catalogue, and which should ever reach `auto`?
3. **Who is incident commander** for `commander` actions, and should approval ever be possible
   away from the Mac (for example, a phone notification that opens the app)?
4. **Which assets are protected** (domain controllers, logging, backups, break-glass accounts),
   and where does the asset list with tags come from?
5. **Alert intake:** which tools send alerts, and in which format?
6. **Authority:** does your organisation's incident response policy allow automated containment,
   and who must be told when an `auto` action runs?

## Requirements (proposed ids)

| Id | Requirement |
|---|---|
| IR-001 | A `response` capability and two tools (`list_actions`, `propose_action`); no free-form actions |
| IR-002 | A user-written, reviewed catalogue: every action has an undo, a time to live, targets, limits and a tier; irreversible operations are not allowed |
| IR-003 | A controller that enforces scope, limits, tier and expiry in code, with a breaker, kill switch, launch recovery and an audit entry for every decision |
| IR-004 | Host-side adapters with their own address rule and Keychain keys; Test connection |
| IR-005 | Optional alert intake (loopback or LAN with a token), strict decode, grouping into incident tasks |
| IR-006 | Incident tasks first in the queue; optional resident triage model |
