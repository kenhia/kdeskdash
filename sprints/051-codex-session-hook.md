# Sprint 051 — `codex-pub.sh hook`: the writer of the Codex session feed

**Proposal:** korg:5158 (after korg:5058, the kdashdata CD-34 contract).
**Covers:** WI 5156.
**Branch:** `051-codex-session-hook`, off `ab9e9cb`.

Run as karc leg `kdeskdash-08d5f5` on kai, overseen. The brief (proposal
comment 5298) set the limits. Writes go in kdeskdash only, with no
`hooks.json` edited on any host. Nothing is installed on kai, kubs0 or cleo.
No credential is created, moved or printed. Probes run in a scratch
`CODEX_HOME` with no login. `blocked` is wired only if a probe shows the
permission event firing.

## Premise check

WI 5156 holds. `codex-pub.sh` had only `poll`. The CD-34 schema and registry
row are on kdashdata `main` (`6a5cd48`) and name this script's `hook` mode as
the writer, "not yet built". No guiding plan lists kdeskdash. One premise in
the brief has drifted. It says publisher releases have no path to cleo (WI
4651), but sprint 050 gave cleo `deploy-publisher-cleo`. That recipe still
carries only `claude-pub.sh` and `VERSION`, so the conclusion stands for this
script.

## What was measured

kdashdata 031's probe stopped where an unauthenticated Codex stops, at the
401. **A local stub Responses server** (`.scratch/mock/mock.py`, stdlib
Python, configured as the scratch home's `model_provider`) took it further.
Turns completed and tools ran, with no credential anywhere. The tests use the
payloads it captured. All of this was on codex-cli 0.173.0 on kai.

- **Stop**: `session_id`, `turn_id`, `transcript_path`, `cwd`, `model`,
  `permission_mode`, `stop_hook_active`, `last_assistant_message`. No
  timestamp.
- **PreToolUse / PostToolUse**: the top-level fields first, then `tool_name`
  (`Bash`), then the nested `tool_input`, `tool_response` and `tool_use_id`.
  The cargo always follows every field the script reads, so first-match
  parsing holds.
- **A subagent shares its parent's `session_id`.** `spawn_agent` produced a
  `SubagentStart` (with `agent_id`) and the worker's own `UserPromptSubmit`
  (with `agent_id`). The worker's end came as `SubagentStop` with
  `agent_transcript_path`, never as a Stop. Without the filter, a worker
  would write its parent's row.
- **PermissionRequest fires.** It needs the interactive TUI, driven under a
  pty with `-a on-request` and a `require_escalated` command. It fires after
  PreToolUse and before the approval prompt, and the turn holds there.
  Approving (`y`) resumes it with a PostToolUse for that command, then Stop.
  Denying (`n` or Esc) aborts the turn and **fires nothing at all** until
  SessionEnd. Its `tool_input` adds a `description` that PostToolUse's lacks,
  and it has no `tool_use_id`. `codex exec` is approval-never, so it never
  fires there. That meets CD-34's bar for writing `blocked`: seen firing
  before an approval prompt, with the answer resuming the turn.

## Decisions

- **Event from the payload, one command line for every event.** Codex sends
  `hook_event_name`, so the command is the same everywhere:
  `/home/ken/.codex/kdeskdash-pub/codex-pub.sh hook`. That is the path
  ksitrep's two-owner fixture already assumes, beside the poll unit's script.
- **Stem `KDASH_CLAUDE_REDIS`**, from the registry row. All three session
  families go on one handle. `poll` stays on `KDASH_CENTRAL_REDIS`.
- **`blocked` wired** on PermissionRequest. It clears on the PostToolUse of
  the *same command* (matched by a cksum of `tool_input.command`, because
  there is no id), on Stop, or on the next prompt. The command match matters
  because a parallel tool finishing must not read as the user's answer. This
  is one refinement to CD-34's "tool events refresh `ts` without changing
  `status`": the answer's PostToolUse is the one tool event that does change
  it. I flagged it for the overseer, since the contract text is kdashdata's.
- **Synchronous sends, bounded.** The declarations are `async`, so Codex does
  not wait. A disowned sender can be cut off when `codex exec` exits, and it
  would hide the cost the brief asked to measure.
- **Two races, guarded.** SessionStart and the first prompt arrive
  milliseconds apart in `codex exec`. Status writes therefore go under a
  per-session `mkdir` lock, and SessionStart writes no status once a turn has
  been recorded (except on resume). A Stop that lands after SessionEnd's DEL
  would recreate a ghost row for 2 h, so SessionEnd leaves a tombstone.
- **Tool events never create a record.** A keepalive for a session this host
  has no status for would write a hash with no `status`, which CD-34 readers
  reject. They need the `.live` marker.
- **Subagent turns stay strictly out**, as CD-34 says, so their tool events
  do not keep the parent fresh either. A parent sitting in a long
  `wait_agent` will grey on the ladder after 15 minutes. If that matters, it
  is a contract change for kdashdata, not this script's call.
- **stdout `{}`**: measured harmless on every event. With it, the approval
  prompt still appears.
- **`jstr` now unescapes** (ghcp-pub.sh's version), so a Windows `cwd` comes
  through as `D:\src\…`. `poll`'s uses are unaffected, and its tests still
  pass.

## What shipped

- `publisher/codex-pub.sh`, with the `hook` mode and its header.
- `publisher/tests/codex-hook-shape.sh` (ctest `test_publisher_codex_hook`):
  32 cases over four real payload captures in
  `publisher/tests/fixtures/codex/hooks/`.
- `publisher/VERSION` is 2.8.0. Also updated: `publisher/README.md` (a
  session-hook section), `docs/deploying.md` (the 2.8.0 note) and the
  README tree.

## Run time against Codex's 3 s limit

| Case | Time |
|---|---|
| Every event, live against central (`rpi53:6379`), both probes | 11–42 ms |
| Redis unreachable (`kdash-pub`'s own connect timeout) | 1.52 s |
| SessionEnd behind another event's held lock **and** Redis unreachable | 2.6 s |
| A lock abandoned by a killed holder (> 5 s old), live Redis | 40 ms |

The lock wait was cut from 1.5 s to 1.0 s once the third row measured 3.1 s.

## Live acceptance (a triggered test, not a soak)

Run on kai with the scratch home's `hooks.json` pointing at this tree's
script through a timing wrapper, using the real `kdash-pub` 0.1.0-6381ec3
against central (auth from `/etc/khomelab/secrets.env`, never printed).

- `codex exec` (session `01a23f09-a9d5-…`): awaiting → working → working →
  awaiting → absent. After exit, `get` answered "is not set".
- TUI with approval (session started 1796353937): awaiting → working →
  **blocked** (ts 1796353938, held 6 s) → working (ts 1796353944) → awaiting
  → absent. `started_ts` 1796353937 matched the session's creation second.
  `model` was `mock-model` verbatim, `project` was `live` and `host` was
  `kai`.

## Follow-ups

- **WI 5163**: whether `deploy-publisher-cleo` carries `codex-pub.sh`, and
  where. This needs Ken's decision. It installs on cleo, and cleo's
  `hooks.json` is edited by hand and re-approved in `/hooks`.

## Deployed

2026-12-03 19:18–19:21 PST, from the karc ship turn of leg `kdeskdash-08d5f5`
on kai, after PR #61 squash-merged as `70e4e24`. The overseer's clearance
(korg:5158 comment 5304) ruled each `.sprint-deploy` step.

- **`deploy-panels`** (skill), run per the ruling. `just publish` cut
  `kdeskdash 0.28.0-70e4e24`. It is a new panel version only because
  `CMakeLists.txt` gained the ctest, and the binary is functionally unchanged.
  `just deploy` installed it on **rpidash2** and **rpidash3**. `just versions`
  reports both boards as `kdeskdash 0.28.0-70e4e24`, both units are `active`,
  and `kddss` saved a frame from each
  (`deploy-0.28.0-70e4e24-rpidash{2,3}.png`).
- **`recipe: publish-publisher`**, run per the ruling. It published
  `kdeskdash-publisher 2.8.0-70e4e24` and moved `latest` to it. The store's
  `codex-pub.sh` has sha256 `d05d2684…77f1c6`, the same as merged `main`.
  Those are the bytes the pre-merge live probe ran against central.
- **`recipe: deploy-publisher-cleo`** was **deliberately skipped**, per the
  ruling. How cleo gets this script is WI 5163, and that is Ken's choice. cleo
  stays on publisher 2.7.1-d0e2b34, which has no `hook` mode.
- **No install on kai or kubs0**, and no `hooks.json` was edited anywhere.
  Nothing writes `codex:session:*` until a host registers the hook through
  ksitrep's installer (korg:5159) and the k-homelab host installs. The first
  live record from a real session is WI 5054's trigger.
