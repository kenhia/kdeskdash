# claude-feed publisher

Publishes Claude Code session activity (hooks) and subscription usage limits
(statusline + a session-free `poll` mode) from each dev machine to the
claude-feed Redis, where the dashboard's `claude` mode reads it. One bash script
plus `kdash-pub` — kdashdata's publisher CLI, which brings the khlenv-resolved
endpoint, CD-12 auth and the key grammar. No `redis-cli`, no `jq`. Works on
Linux, on macOS (BSD userland, `/bin/bash` 3.2 — since 2.4.0) and on Windows
under Git Bash (Claude Code runs hooks/statusline via Git
Bash when it is installed).

**Where it writes is a khlenv stem, not a hostname.** One home:
`KDASH_CLAUDE_REDIS`, which has named the central `rpi53:6379` (authenticated)
since the CD-7 relocation closed out in kdashdata sprint 005. The dual-write
window that carried the move — an unauthenticated `rpidash2:6380` leg alongside
central — is retired along with the old home, and so is `--no-auth`. See
`KDD_LEGS` below.

Contract and rationale: `sprints/007-claude-mode/plan.md`; the generalized
one-key-many-writers pattern:
`docs/solutions/best-practices/independent-writers-need-independent-stamps.md`.

Managed Linux hosts don't install from this directory: `just
publish-publisher` puts a versioned bundle (both publishers, the two poll
units and the Copilot hook template) in the homelab package store as
`artifacts/kdeskdash-publisher/<version>/`, and k-homelab's recipes install
from *that* (see `docs/deploying.md`, "The publisher bundle"). cleo, the one
unmanaged feed host, is kept current from the same bundle by `just
deploy-publisher-cleo` (sprint 050, korg WI 4651); the manual steps below are
its first install, and the path for any other unmanaged machine.

**Three publishers ship from this directory**, on one version clock. Everything
above and below is about `claude-pub.sh`, the Claude Code feed. Its sibling
`ghcp-pub.sh` does the same job for GitHub Copilot CLI sessions and has its
own section near the end — read it before touching either, because the two
feeds look identical and the Copilot one can say strictly less. The third,
`codex-pub.sh` (since 2.7.0), publishes Codex's usage limits (`poll`) and,
since 2.8.0, its live sessions (`hook`); it has the last section.

## Install (per machine, once)

0. **`kdash-pub` must already be on the machine** at its fleet path —
   `/usr/local/bin/kdash-pub` on Linux, `C:\tools\bin\kdash-pub.exe` on Windows
   (kdashdata CD-13; installed by kdashdata's `just deploy`, one
   `knarr deploy kdash-pub` across the fleet, cleo included). Without it this
   script publishes nothing and drops a `no-kdash-pub` breadcrumb in its state
   dir. `kdash-pub --version` is the check; `kdash-pub --app kdeskdash endpoint`
   additionally proves khlenv and auth work on that host.
1. Copy `claude-pub.sh` to `~/.claude/kdeskdash-pub/claude-pub.sh` and make it
   executable (`chmod +x`; not needed on Windows).
2. Merge `settings-fragment.json` into user-level `~/.claude/settings.json`,
   fixing the two command paths to that machine's absolute script path.
   **On Windows, name the interpreter explicitly** — a bare `.sh` path is not a
   runnable command there:

   ```
   C:/PROGRA~1/Git/bin/bash.exe C:/Users/kenhi/.claude/kdeskdash-pub/claude-pub.sh hook
   ```

   Read "Windows: why the hook command names `bash.exe`" below before
   shortening that to the script path alone — the short form fails silently and
   unattended.
3. Done. Statusline config hot-reloads. Hooks were long assumed to be
   snapshotted at session start, but on 2.1.211 a newly-merged hook fired in a
   session that was **already running** (verified 2026-07-19 on cleo: adding the
   AskUserQuestion hooks mid-session produced a `blocked` publish without a
   restart). Treat pickup as likely-immediate but not guaranteed — restart the
   session if a hook change must take effect.

Requirements: Claude Code ≥ 2.1.80 (statusline `rate_limits`), a Claude.ai
Pro/Max login (API-key auth gets no `rate_limits`; the publisher then skips the
limits hash and the dashboard shows "no data yet").

Environment overrides:

| var | default | what it does |
|---|---|---|
| `KDD_LEGS` | `claude` | Comma-separated homes to write. `claude` = `--stem KDASH_CLAUDE_REDIS`; `central` = `--stem KDASH_CENTRAL_REDIS`. Both resolve to `rpi53:6379` today and are kept apart deliberately, so the claude family can move again without touching this script. The retired `interim` name is **not** an alias for anything — like any unknown name it publishes nowhere rather than guessing, which is what stops a stale caller resurrecting the dual-write. The first leg is also the one the poll guard reads. |
| `KDD_PUB_BIN` | first of `/usr/local/bin/kdash-pub`, `/c/tools/bin/kdash-pub.exe` | The CLI to exec. Checked for executability however it is chosen, so an override naming a missing file degrades to the breadcrumb rather than failing silently. |
| `KDD_STATE_DIR` | `~/.claude/kdeskdash-pub/state` | Throttle/title state. Exists so the batch-shape test never touches a real install's state. |

No host or port is hardcoded any more: the endpoint comes from khlenv, so moving
a home is a store edit rather than a sweep of every publisher host.

## `poll` mode — usage limits with no session running

The statusline only runs while a session is rendering, so on a statusline-only
install the USAGE gauges freeze the moment the last session ends. `poll` mode
refreshes `claude:limits` from whichever session-free source the machine has.

### Choosing a source, per machine

A decision table, not a recommendation — machines differ:

| Your machine | Path | What you get / give up |
|---|---|---|
| Runs the Claude **desktop app** | **file** — the app's own `plan-usage-history.json` | Percentages only, no network, no credentials, no terms question. No reset stamps, no model-scoped window. |
| Headless with **live Claude Code CLI credentials** | **oauth** — the endpoint the official client polls | Everything: percentages, reset stamps, the model-scoped weekly window. Needs `user:profile` scope and a maintained `~/.claude/.credentials.json`. |
| Neither | statusline only | Gauges update while you work and grey between sessions — which is at least honest now (the panel greys per gauge on the writer's own cadence). |

One machine on the oauth path covers the whole fleet's scoped gauge — the
quota is account-global, so more pollers add freshness, not coverage. The
`.credentials.json` caveat matters: the **CLI** maintains that file, the
desktop app neither writes nor refreshes it, so on a desktop-only machine it
sits expired and the oauth path correctly declines (the fleet's cleo is
exactly this case, hence its scheduled task rides the file path).

The access token in that file lives 8 hours. When the poll finds it expired it
asks the CLI to refresh it (sprint 048): `claude auth status`, then the
smallest `claude -p` turn, run with `--setting-sources project` from `$TMPDIR`
so no hook publishes a session for it. That happens at most once an hour, and a
token still dead afterwards leaves `state/oauth-expired`, which the next poll
that finds a valid token removes — however it got valid, an interactive
`claude auth login` included (2.7.1, korg WI 4793). A refresh cannot
move the sign-in's own end date: when the CLI warns that the sign-in ends,
run `claude auth login` interactively.

- **file** — `plan-usage-history.json`, which the Claude **desktop app**
  writes whether or not any session runs. Until 2026-11 it sampled every 5
  minutes. Since the Windows app moved its data (to
  `%LOCALAPPDATA%\Claude-Data\<package>\`), samples land hours apart, so the
  poll takes a fresh sample (≤ 15 min) first, then oauth, then any sample. An
  old sample is published with its own observation time, so the panel greys it
  and any fresher writer outranks it. A sample with no `fh` means no five-hour
  window on this plan. No network, no credentials. Percentages only — this
  file carries no reset timestamps, and the script deliberately leaves the
  `*_resets_at` fields untouched rather than writing a sentinel.
- **oauth** — `GET api.anthropic.com/api/oauth/usage` with the CLI's own
  credentials (`~/.claude/.credentials.json`), for headless hosts. Supplies
  reset timestamps too. The `User-Agent: claude-code/<version>` header is
  load-bearing (see the comments in the script); if no CLI version can be
  resolved the call is skipped entirely.

`updated_at` is the **observation** time, not the publish time, and `poll`
reads it back before writing: it never publishes over a fresher observation,
so a live statusline on any host always wins. Run it on a ~5-minute timer —
no faster; that is the desktop app's own cadence against the same endpoint.

### The `claude:limits` contract

One hash, several independent writers on different cadences. The rules that
keep them from corrupting each other (the generalized pattern is in
`docs/solutions/best-practices/independent-writers-need-independent-stamps.md`):
stamps are observation times; last observation wins via read-back; a writer
sets only fields it can actually supply, never a sentinel for unknown; and a
field-set whose availability differs by source gets its **own** stamp and its
own read-back guard — otherwise a file-source write (newer, but blind to the
scoped fields) would leave the scoped gauge frozen and looking fresh.

| field | writers | notes |
|---|---|---|
| `five_hour_pct`, `seven_day_pct` | all | percent used, headline windows |
| `five_hour_none` | all (2.5.0+) | 1 when the source reports **no five-hour window** (oauth `"five_hour":null`, a statusline `rate_limits` with no `five_hour` object, a history sample with no `fh`), 0 when it reports one. Written on every headline write, in the same HSET as `updated_at`. kdashdata CD-29 |
| `five_hour_resets_at`, `seven_day_resets_at` | statusline, oauth | unix s; the file source leaves them untouched — except on a no-window write, where every source writes `five_hour_pct 0` and `five_hour_resets_at 0` beside the flag, because the writer that observes no window is the one that clears another writer's leftover five-hour reading |
| `updated_at` | all | **observation** time of the headline set |
| `host` | all | which machine produced the observation |
| `source` | all | `statusline` \| `file` \| `oauth` |
| `expected_refresh_s` | all | writer's cadence (statusline 60, poll 300); the panel greys a gauge past stamp + cadence + 60s grace |
| `scoped_model` | oauth | display string (e.g. `Fable`); the API's model id is null — render it, never match on it |
| `scoped_pct` | oauth | percent used, model-scoped weekly window |
| `scoped_resets_at` | oauth | unix s |
| `scoped_active` | oauth | 1 when this window is the binding constraint |
| `scoped_count` | oauth | `weekly_scoped` entries seen in `limits[]`; ever >1 means the flat fields need to become indexed |
| `scoped_updated_at` | oauth | independent stamp for the scoped set — the load-bearing rule above |
| `scoped_expected_refresh_s` | oauth | cadence for the scoped set |

### Terms of service, plainly

Users forking this deserve to know which line they're standing on. The
statusline and file paths read local first-party data written to your own
disk by software you're licensed to run — no terms surface at all. The oauth
path reads your own quota counter from an undocumented first-party endpoint
with your own client's credentials at the official client's own cadence; the
consumer terms' automated-access clause can be read against any scripted
call, so this is a judgment call each user makes — the practical risk is the
endpoint changing shape, which the publisher treats as "keep the last value",
never as zero. **Browser-cookie scraping is deliberately not implemented**:
tools in this space (the CodexBar lineage this design was researched against)
ship a tier that lifts `sessionKey` from a browser cookie store to call
`claude.ai/api/*`. That is the one method that reads squarely as prohibited
automated access, and a `sessionKey` is a full-account bearer credential —
either reason alone disqualifies it.

### Windows: why the hook command names `bash.exe`

The hook and `statusLine` commands must name the interpreter. A bare,
interpreter-less `.sh` path only runs if the launcher happens to route it
through sh/Git Bash; when Claude Code launches it through PowerShell instead,
PowerShell's native-command fallback hands the `.sh` to ShellExecute, and
because `.sh` has no registered handler Windows pops a modal **"How do you want
to open this file?"** picker instead of running the publisher.

It fails *unattended and silently*: the desktop app re-spawns Claude Code on its
own (`WarmLifecycle:preview`), every warm-up fires SessionStart, and the
transcript still records `hookErrors: []` because the ShellExecute launch
"succeeds". Observed on cleo 2026-07-30 (Claude Desktop 2.1.219): several
identical pickers queued up overnight, and the warm-ups that produced them left
no `.start` file in `state/` while the ones that really ran the hook did.

No single unquoted command string works under all three Windows shells:

| form | sh / Git Bash | PowerShell | cmd.exe |
|---|---|---|---|
| bare `.sh` path | works | **picker dialog** | error |
| fwd-slash `bash.exe <script>` | works | works | error (`/` parsed as a switch) |
| quoted backslash `"...bash.exe" <script>` | works | fails (string literal, needs `&`) | works |
| `.cmd` shim | works | works | error (same `/` issue) |

Forward slashes plus an explicit `bash.exe` covers both launchers actually
observed in play. cmd.exe stays uncovered but fails *loudly* with an error
rather than a modal dialog, which is the acceptable failure mode. `PROGRA~1`
(the 8.3 short path) avoids the space in `Program Files`, so nothing needs
quoting. A `.cmd` shim was prototyped and discarded — it adds a file without
improving coverage.

**Do not "fix" the picker by clicking through it.** Choosing an app in that
dialog registers a permanent user association
(`HKCU\...\Explorer\FileExts\.sh\OpenWithList`). On cleo `.sh` is now bound to
`Code - Insiders.exe`, so a future stray ShellExecute *silently* opens the
script in VS Code instead of prompting — the symptom disappears while the bug
remains.

Linux hosts are unaffected (`.sh` is executable there), and on kai and kubs0
k-homelab's `claude-hooks` recipe owns these entries in any case.

### Windows (scheduled task, the cleo install)

Registered from an unelevated PowerShell — `-LogonType S4U` needs elevation,
so the task runs Interactive, and an Interactive console app **always** flashes
a window; `poll-hidden.vbs` is the shim that suppresses it (window style 0,
wait-on-return true so the exit code and time limit still apply). Copy it next
to the script, then:

```powershell
$vbs      = "$env:USERPROFILE\.claude\kdeskdash-pub\poll-hidden.vbs"
$action   = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B //Nologo `"$vbs`""
# RepetitionDuration must be finite: [TimeSpan]::MaxValue is rejected as out of range.
$repeat   = New-ScheduledTaskTrigger -Once -At (Get-Date) `
              -RepetitionInterval (New-TimeSpan -Minutes 5) `
              -RepetitionDuration (New-TimeSpan -Days 3650)
$atlogon  = New-ScheduledTaskTrigger -AtLogOn
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable `
              -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
Register-ScheduledTask -TaskName 'kdeskdash-claude-poll' `
  -Action $action -Trigger $repeat,$atlogon -Settings $settings
```

Two more Windows traps the shim and script already handle, so don't "fix" them
away: `bash` on PATH may be WSL, not Git Bash (the vbs resolves
`%ProgramFiles%\Git\bin\bash.exe` explicitly), and the MSIX-packaged desktop
app redirects `%APPDATA%\Claude\...` into
`%LOCALAPPDATA%\Packages\Claude_<hash>\LocalCache\Roaming\Claude\` for some
processes, and since 2026-11 keeps its data in
`%LOCALAPPDATA%\Claude-Data\<package>\` instead — `from_file` probes all three.

### Linux headless (systemd user timer, the kai install)

See `deploy/` conventions; the unit pair is documented with the sprint-023
record. `OnUnitActiveSec=5min`, `Persistent=true`, and lingering enabled so it
survives logout. systemd user units get a minimal PATH — `cli_version()`
probes the usual install locations itself, but verify the first run under the
timer, not just an interactive shell.

## Smoke test

One home since the CD-7 close-out, so this is a single check. `kdash-pub` is
what prints the endpoint, so the smoke test cannot disagree with the publisher
about where the feed lives.

```sh
printf '%s' '{"hook_event_name":"SessionStart","session_id":"smoke-1","cwd":"/tmp/smoke"}' \
  | ~/.claude/kdeskdash-pub/claude-pub.sh hook

key=claude:session:$(hostname -s):smoke-1
at() { redis-cli -h "${1%:*}" -p "${1##*:}" "${@:2}"; }   # kdash-pub prints host:port

at "$(kdash-pub --stem KDASH_CLAUDE_REDIS endpoint)" hgetall "$key"   # needs REDISCLI_AUTH

# And the read the poll guard makes, without a socket of your own:
kdash-pub --stem KDASH_CLAUDE_REDIS hget claude:limits updated_at

printf '%s' '{"hook_event_name":"SessionEnd","reason":"other","session_id":"smoke-1","cwd":"/tmp/smoke"}' \
  | ~/.claude/kdeskdash-pub/claude-pub.sh hook   # cleans up + pushes a recent record
```

Neither address is written down here any more — both come from khlenv.

What the script hands to `kdash-pub` is pinned by `publisher/tests/batch-shape.sh`,
which runs in `just check` as `test_publisher_batch`. It stubs the CLI, so it
needs no network and no installed binary.

## Fleet notes (2026-07-03; AskUserQuestion hooks 2026-07-19; poll mode 2026-08-04)

- `kai`: installed (Claude Code 2.1.198). Poll: systemd user timer
  `kdeskdash-claude-poll` on the **oauth** path — the fleet's source of the
  scoped gauge and reset stamps (recorded as k-homelab WI #963).
- `cleo`: installed (Git Bash at `C:\Program Files\Git\bin\bash.exe`; script path
  written with forward slashes). Local state lands in `%USERPROFILE%\.claude\kdeskdash-pub\state`.
  Poll: scheduled task `kdeskdash-claude-poll` on the **file** path (its
  `.credentials.json` is expired and the desktop app never refreshes it).
- `kubs0`: installed (Claude Code 2.1.199 at `~/.local/bin/claude`). Interactive
  sessions run the full lifecycle; headless `claude -p` on 2.1.199 does not
  reliably await SessionEnd hooks at exit, so a `-p` run can leave a session
  hash behind — the dashboard's idle→stale ladder + 2h TTL absorbs it.

## Session name (`title`)

Each row on the dashboard is labelled with Claude's own session name. It is in
**no** hook or statusline payload — the hook `session_title` field carries only a
user-set `--name` / `/rename` and is usually empty. The auto-generated name lives
only in the transcript JSONL, as one of two record types:

| record | source |
| --- | --- |
| `{"type":"ai-title","aiTitle":"…"}` | CLI / Code sessions |
| `{"type":"custom-title","customTitle":"…"}` | desktop app auto-name; also CLI `--name` / `/rename` |

Both are rewritten as a session evolves, so `title_from_transcript()` takes the
**last record of either type**. Measured over 55 local transcripts (2026-07-27):
the last title record sits median 3 / p90 15 / max 24 lines from EOF, so the
bounded `tail -n 100` never misses one, and only 1/55 carried both types —
last-in-file settles that case. Sessions with no title at all genuinely have no
such record anywhere in the file (verified), not one beyond the tail window.

Because `transcript_path` is on every hook payload, this yields a name for **all**
sessions — TUI, VS Code, desktop app, headless — where the old statusline-only
`session_name` source covered TUI alone. The statusline still writes `title`; it
simply agrees now.

**The name lags.** Claude generates none for the first few turns, so `title` is
empty early in a session; the dashboard falls back to repeating `project` in a
muted tone. Unlike the `blocked` status there is **no deploy-ordering
constraint** — `title` has always been an accepted hash field, so publisher and
dashboard can land in either order.

## Blocked-on-you (AskUserQuestion)

`PreToolUse` and `PostToolUse` fire for **every** tool (see the keepalive
below); on `AskUserQuestion` they publish `status blocked` / `status working`,
because an agent sitting on a question dialog is hard-blocked on Ken and would
otherwise still read WORKING on the dashboard. The script branches on
`tool_name` itself rather than trusting the matcher, so neither behaviour
depends on how the events happen to be registered.

Verified against Claude Code 2.1.211 (2026-07-19): `AskUserQuestion` does fire
both hooks, `PreToolUse` before the dialog is presented. The `Notification` hook
does **not** fire for it — a matcher-less Notification hook logged nothing — so
there is no fallback trigger. Re-verify on major CLI upgrades. Note that headless
`claude -p` disables `AskUserQuestion` outright, so this can only be exercised
interactively.

The hook payload carries the full question text and the user's answer. The script
reads nothing but `tool_name`; prompt content never reaches Redis.

If the user escapes a question rather than answering, `PostToolUse` may not fire
(it is documented as running on tool *success*). No ghost results: `status` is a
single field every event overwrites, so the next `UserPromptSubmit`/`Stop` clears
it, with the idle→stale ladder as a backstop.

**Upgrade ordering.** The dashboard's `cf_session_from_fields` rejects a session
record whose `status` it does not recognise, so a publisher emitting `blocked` at
a Pi still running an older binary makes those rows *vanish* rather than degrade.
Deploy the dashboard to `rpidash2` first, then merge these hooks on the machines.

## Keeping a working session alive

The dashboard greys a `working` row to IDLE once its `ts` is `CF_IDLE_S` old
(15 minutes, `src/claude_feed.h`), and to STALE at 40. That is right for a
parked session and wrong for a busy one: between `UserPromptSubmit` and `Stop`
a long turn emits no lifecycle event at all, so a session that works for forty
minutes goes grey while it is still cranking (korg #1360).

`PreToolUse`/`PostToolUse` on every tool close that gap. Any tool that is not
`AskUserQuestion` takes a fast path near the top of `hook_mode` which refreshes
`ts`, re-arms the TTL, and exits before the transcript enrichment.

**It writes `ts` and nothing else — never `status`.** A backgrounded Bash call
or a subagent can fire tool hooks while the main agent sits on an
`AskUserQuestion`; a keepalive that wrote `status working` would silently
downgrade a `BLOCKED ON YOU` row to WORKING. Writing only `ts` means it can
make a row fresher but can never change what the row claims. The dashboard is
fine with a bare `ts` update: `cf_session_from_fields` wants `status` and `ts`
in the *hash*, not in any single write.

**Throttled to `KDD_HEARTBEAT_MIN_S` (120s)** by a per-session `<sid>.hb` stamp
in the state dir, the same shape as the statusline's `limits.stamp`. Seven
writes cover a 15-minute window, so one dropped heartbeat can never grey a row.
Without the throttle this would publish on every tool call.

**Cost.** The events are unmatched now, so the script runs once per tool call in
every session on the machine. Throttled out that is a bash start plus three
`sed`s — the fast path is ordered ahead of `cwd`/`project`/`transcript_path`
for exactly this reason. Most noticeable on cleo, where Git Bash process
creation is slow.

**What it does not fix.** No hook fires *during* a tool, so a single very long
tool call — a 25-minute build under `Bash` — still crosses `CF_IDLE_S` and
greys. Closing that would take a background timer, deliberately out of scope:
the keepalive is a balance, not a step toward a daemon.

**`ts` now means "last sign of life", not "last lifecycle event",** and the
row's age readout on the panel changes meaning with it. For a glance device
that is the more useful reading, but it is a real change to what the number
says.

**No ordering constraint**, unlike the `blocked` status above: the keepalive
adds no new field and no new status value, so an older dashboard reads it
correctly. The two halves of the rollout are order-independent too — an
unmatched hook against an old script hits the `AskUserQuestion` re-check and
exits (wasted forks, no wrong data), and a new script under an
`AskUserQuestion` matcher simply never reaches the keepalive.

## Where the hook registration lives

`settings-fragment.json` here is the reference for **unmanaged** hosts (cleo),
installed by hand. On kai and kubs0 the entries are owned by k-homelab's
`claude-hooks` recipe, which reports drift against its own copy of the event
table in `recipes/claude-hooks/settings_merge.py` — so a hand edit to
`settings.json` there is reverted by the next apply, and a matcher change has
to land in both places (korg #1362).

## SessionEnd and Stop are synchronous by design

Every event publishes fire-and-forget (backgrounded `send`) except **`Stop` and
`SessionEnd`**, which use `send_sync`.

`SessionEnd` has always been synchronous, and is registered `"async": false`.
**The reason first given for it — that a backgrounded DEL loses the race with
process-group teardown — is not what was happening**, and WI 2809 measured it:
a `SessionEnd` hook that sleeps 6 s runs to completion, and the `SessionEnd`
branch driven by hand deletes a seeded key correctly. The hook is not killed.

The real hazard is **ordering**. A disowned sender makes a session's events
*concurrent* writers against one key with no ordering between them, so
`SessionEnd`'s DEL can land and then be undone by a straggler queued earlier —
leaving a row reading `working` for the full 2h TTL. Three headless `claude -p`
sessions reproduced it 3 of 3, and the surviving rows named their own cause:
each carried `started_ts` (written only by SessionStart) and `title` (written
only by the enrichment block SessionEnd never reaches).

`Stop` is synchronous for that reason, not for the teardown one. It is the only
straggler close enough to overtake the DEL — in print mode `SessionEnd` follows
it by 13–19 ms — and being backgrounded it was frequently torn down before it
published at all, which is why a finished turn so often failed to reach
`awaiting`. With it synchronous: 0 of 6 sessions left a row behind.

The cost is one extra synchronous write per turn end, paid where nothing is
waiting on it. The interactive events stay fire-and-forget on purpose: a dead
Redis must never slow a Claude session down. The hook-level 5 s timeout bounds
the worst case, and `kdash-pub`'s own is 1.5 s per leg.

---

# GitHub Copilot CLI publisher (`ghcp-pub.sh`)

Publishes GitHub Copilot CLI session activity to `ghcp:session:{host}:{sid}`,
so kxeneon's Agents panel shows Copilot sessions beside Claude ones. Sibling of
`claude-pub.sh`: same `kdash-pub` transport, same stem
(`KDASH_CLAUDE_REDIS` carries both `claude:*` and `ghcp:*` by the registry's
own row), same 2 h TTL, same 2-minute keepalive throttle, same
fire-and-forget-and-exit-0 posture.

Contract: kdashdata `contracts/schemas/ghcp-session.schema.json` (CD-21). The
field names are `claude:session`'s on purpose, so every consumer's display
ladder applies to both families unchanged.

## The event name is an argument

The one shape difference that matters. Claude Code puts `hook_event_name` in
the payload; **Copilot puts the event name nowhere at all**. The only thing
that knows which event fired is the hook declaration that invoked the script,
so it passes the name:

```
ghcp-pub.sh sessionStart      # stdin = the hook payload
```

`ghcp-hooks.json` is the shipped template and wires all five. A declaration
that passed the wrong name would publish one event under another, so the test
reads the names back out of the template and checks each command passes its
own.

## What this feed cannot say, and why

Measured on kai against Copilot CLI **1.0.85** (sprint 038), re-confirming
sprint 012's probe of 1.0.83 — same six events, same order, same units.

The complete user-level hook set is `sessionStart`, `sessionEnd`,
`userPromptSubmitted`, `preToolUse`, `postToolUse`, `errorOccurred`.

- **No turn-end event.** Nothing fires when the agent finishes replying and
  hands control back. So this publisher raises `working` and clears the key,
  and can never emit **`awaiting`**. A Copilot session genuinely waiting on its
  user keeps saying `working` until the reader's freshness ladder ages it
  (fresh → idle at 15 min → stale at 40 min). That window is the feed's known
  blind spot, and it is why the ladder is not optional for this family.
- **`blocked` has no source either**, and sprint 038 measured the approval path
  rather than assuming it. A refused tool fires `preToolUse` and then **no
  `postToolUse` at all** (3 pre / 0 post, measured) — so `preToolUse` fires
  *before* the permission decision and is the last event before a session sits
  on an approval dialog. It is equally the event before every auto-approved
  tool, and carries nothing that separates the two.

  The tempting move is therefore wrong: `claude-pub.sh` can publish `blocked`
  because `AskUserQuestion` is one specific tool whose whole purpose is to block
  on the user. Copilot's block is a property of the **permission system**, not
  of a tool. Emitting `blocked` on `preToolUse` and `working` on `postToolUse`
  would mark every long-running build as blocked — which is the busiest a
  session ever is.

- **No model and no title on any event.** Payloads carry `sessionId`,
  `timestamp` and `cwd`, plus per-event extras (`source`/`initialPrompt` on
  sessionStart, `toolName`/`toolArgs` on tool events, `toolResult` on
  postToolUse, `reason` on sessionEnd). The schema marks both fields normally
  absent and the view falls back to `project`.

  Both values *do* exist on disk — `~/.copilot/session-state/<sid>/events.jsonl`
  has `selectedModel` in its `session.start` record, and `workspace.yaml` has a
  `name`. Reading them is deliberately **not** done here. `name` carries a
  `user_named` flag, and when it is `false` — the default — the "name" is the
  user's raw initial prompt, so publishing it would put prompt text in Redis
  and break the rule `claude-pub.sh` keeps (R20). Anyone wiring these later has
  to gate on `user_named` and should say so where the gate is.

- **A mistyped event name fires nothing and warns nothing.** There is no error,
  no log line, no startup validation. This is why the template's names are
  asserted by a test rather than reviewed by eye.

## Milliseconds — the trap on this feed

Copilot's `timestamp` is in **milliseconds** (measured: `1789622590920`).
Published unconverted it is a stamp about a thousand times further into the
future than now, and because every reader treats a negative age as clock skew
and therefore fresh, such a record reads as permanently, convincingly live —
a session that ended weeks ago still showing green, with nothing anywhere
reporting an error.

`ts_of()` divides, and it decides by the **schema's own bound** (`1e11` seconds
is the year 5138; every millisecond stamp after 1973 exceeds it) rather than by
counting digits, so it stays correct if Copilot ever changes the unit. A stamp
that is missing or still out of range falls back to the local clock — a worse
answer than the payload's, and a far better one than a record the schema
rejects silently.

## `userPromptSubmitted` fires *before* `sessionStart`

Reproducibly, by ~5 ms, in `-p` mode — on both 1.0.83 and 1.0.85. So
`sessionStart` is **not** "the first write". `started_ts` is therefore taken
from the sessionStart payload's own stamp and written only by that event;
`hset` merges fields, so the record converges correctly whichever order the two
arrive in.

## What it does not write

**No `ghcp:recent`.** The registry keeps that key optional and *unschema'd*.
A publisher inventing it would be minting a contract this repo does not own, so
`sessionEnd` is a bare `DEL` and nothing else.

**No `errorOccurred` handling.** It is a real event and deliberately unwired:
there is no status this feed could honestly publish from it. Silence beats a
guess.

## Install

Copilot hooks are **user-level JSON files**, one per concern, in
`~/.copilot/hooks/`. There is no `settings.json` to merge into — which is why
`ghcp-hooks.json` ships in the bundle as a deliverable rather than as a
reference fragment. Drop it in as `~/.copilot/hooks/kdeskdash-ghcp.json` and
fix the paths to the machine's own.

**macOS gets its own file**, `ghcp-hooks.darwin.json`: the same five events
with the publisher at `/Users/ken/...` instead of `/home/ken/...`. A hook
command is not `$HOME`-expanded and k-homelab installs the file byte-identical,
so a host whose `$HOME` differs needs a shipped file of its own rather than a
rewrite. `docs/deploying.md` has the platform table; the test asserts the two
files differ only in the path.

Files in that directory are independent: this one sits beside any others (kai
has a `klams-sync.json`) and neither knows about the other.

**No comment keys in that file.** `claude-pub.sh`'s `settings-fragment.json`
carries `"//"` notes because Claude Code tolerates them. Copilot's hook file is
not known to, and the failure mode here is the bad one — an unparseable hook
file would disable every hook in it silently, exactly like a mistyped event
name. Documentation lives in this README instead.

On Windows, name the interpreter explicitly with forward slashes, for the same
reason as the Claude hook (see "Windows: why the hook command names
`bash.exe`"); the template's `powershell` variant already does.

Managed hosts get this from k-homelab's `copilot-hooks` recipe (korg WI 2754),
which installs from the store bundle. cleo installs it by hand (its recipe,
`just deploy-publisher-cleo`, carries only `claude-pub.sh`, `codex-pub.sh` and
their `VERSION` stamps).

## Smoke test

`kdash-pub` is a publisher: it has `hget` but no `keys` and no `hgetall`, so
you need the session id rather than a scan. `copilot --session-id <uuid>` sets
it for a new session, which is what makes this a one-liner:

```bash
SID=$(uuidgen)
copilot --session-id "$SID" -p 'run: sleep 40; echo hi' --allow-all-tools &

# While it runs — status is `working`, ts is a TEN-digit number:
P="kdash-pub --app kdeskdash --stem KDASH_CLAUDE_REDIS"
$P hget "ghcp:session:$(hostname -s):$SID" status
$P hget "ghcp:session:$(hostname -s):$SID" ts

wait
# After it exits — sessionEnd DELs the key, so both print nothing:
$P hget "ghcp:session:$(hostname -s):$SID" status
```

**`ts` must be 10 digits.** Thirteen means the millisecond conversion is broken
and the row will read as live forever. An empty `hget` is an answer, not an
error — it means the key (or the field) is absent.

# Codex publisher (`codex-pub.sh`)

Two modes. `poll` writes `codex:limits` — kdashdata CD-33, a HASH with no TTL
on `KDASH_CENTRAL_REDIS` beside `claude:limits` — with no Codex session
running (sprint 049, korg WI 4939). `hook` writes `codex:session:*` from
Codex's own hook events (sprint 051, korg WI 5156) and has its own section
below, after the smoke test.

**One writer, kai.** Codex limits are account-wide, so a second host adds
freshness, not coverage. kai was chosen because cleo had no release path for
this bundle at the time (korg WI 4651, closed by sprint 050's
`deploy-publisher-cleo`). That recipe carries `codex-pub.sh` to cleo since
sprint 052, but for the **hook** only; cleo runs no `poll` timer.

## Sources, measured on codex-cli 0.171.0

| Order | Source | `source` | Observation time |
|---|---|---|---|
| 1 | `codex app-server` JSON-RPC `account/rateLimits/read` | `app-server` | the read itself |
| 2 | the newest rollout's last `token_count` event | `rollout` | that event's `timestamp` |

The app-server method is marked **[experimental]**, so it is measured rather
than trusted. It answers in under a second, with no session running, and
Codex authenticates the call itself. The script **never reads `auth.json`**.

Logged out, it returns a JSON-RPC error
(`codex account authentication required to read rate limits`). That is not
a zero reading. Nothing is published, the stored reading ages until the panel
greys it, and the reason goes in `~/.codex/kdeskdash-pub/state/app-server-error`.
The rollout fallback stamps the sample with the rollout's own time, so an old
rollout reads as stale, never as fresh.

Two traps, both covered by `tests/codex-batch-shape.sh` (ctest
`test_publisher_codex`):

- **The app-server exits on stdin EOF without answering.** Piping the three
  requests in loses the reply, so the script runs the exchange as a `coproc`
  and closes stdin only after the answer to request 2 arrives. The test's stub
  `codex` behaves the same way.
- **Key order is the server's.** A result line starts `{"id":2,…`, but an
  error line ends `…,"id":2}`. A reader that matched on the prefix logged a
  logged-out host as "no answer". It still published nothing, but it gave
  the wrong reason.

## Windows are keyed by length (CD-33)

300 minutes maps to `five_hour_*` and 10080 to `seven_day_*`, whichever slot
reported them. On Ken's Pro plan (`prolite`), the **primary** slot holds the
weekly window and `secondary` is null. That publishes as a seven-day reading
with `five_hour_none=1` and both five-hour values written as `0` in the same
HSET. A sample with no 10080-minute window is incomplete, so nothing is
published. Other window lengths are outside v1's projection and are ignored.
`limitId`, credits and `rateLimitReachedType` are not written (CD-33).

## Freshness

`updated_at` is the observation time. The script reads the stored value first
and publishes only when its sample is **newer**, so a republish never advances
the stamp and an old rollout never replaces an app-server reading.
`expected_refresh_s` is 300, matching the timer.

## Install (kai)

The bundle carries `codex-pub.sh` and `kdeskdash-codex-poll.{service,timer}`.
The unit expects the script at `~/.codex/kdeskdash-pub/codex-pub.sh`. On a
managed host, the install belongs to k-homelab like the Claude poller's.
Lingering must be on, as it already is on kai.

## Smoke test

```bash
publisher/codex-pub.sh poll
for f in five_hour_none seven_day_pct seven_day_resets_at updated_at source plan_type; do
  printf '%s=%s\n' $f "$(kdash-pub --app kdeskdash --stem KDASH_CENTRAL_REDIS hget codex:limits $f)"
done
```

## Session hook (`codex-pub.sh hook`, since 2.8.0)

Writes `codex:session:<host>:<sid>` — kdashdata CD-34, `claude:session`'s field
set, a HASH with a 2 h TTL on `KDASH_CLAUDE_REDIS` (the same `rpi53:6379` as
`claude:session` and `ghcp:session`, read on one handle). One command line
serves every event, because Codex puts `hook_event_name` in the payload:

```
/home/ken/.codex/kdeskdash-pub/codex-pub.sh hook
```

Register it in `~/.codex/hooks.json` on `SessionStart`, `UserPromptSubmit`,
`PreToolUse`, `PostToolUse`, `PermissionRequest`, `Stop` (all `async: true`,
`timeout: 5`) and `SessionEnd` (**not** async, `timeout: 3` — Codex clamps it to
3 s and waits for it, which is what lets the DEL land before exit). Composing
that file with ksitrep's entries is ksitrep's installer's job, and the
k-homelab host installs follow it; this repo writes no `hooks.json`.

| Event | Writes |
|---|---|
| `SessionStart` | `awaiting` — unless a prompt's `working` already landed (see races) |
| `UserPromptSubmit` | `working` |
| `PreToolUse` / `PostToolUse` | `ts` only, at most once per 2 min, and only for a session this host has a status for |
| `PermissionRequest` | `blocked` |
| the approved command's `PostToolUse` | `working` |
| `Stop` (root turn) | `awaiting` |
| `SessionEnd` | `DEL` |
| `SubagentStart`/`SubagentStop`, anything else | nothing |

No payload carries a timestamp (`ts` is this script's clock) or a title (none
is written). `started_ts` is the UUIDv7 session id's millisecond prefix ÷ 1000;
`model` is Codex's id, verbatim.

### Measured, codex-cli 0.173.0 on kai (sprint 051)

All of it in a scratch `CODEX_HOME`, with no login: the model provider was a
local stub Responses server, so turns completed and tools ran without any
credential. Payloads are in `tests/fixtures/codex/hooks/`.

- **A subagent shares its parent's `session_id`.** Its `UserPromptSubmit`
  carries `agent_id`; its end is `SubagentStop` with `agent_transcript_path`.
  Both are dropped, so a worker can never flip its parent's row. A Stop is also
  checked against the rollout tail for `root_turn_id` ≠ `turn_id`.
- **`PermissionRequest` fires** after `PreToolUse` and before the approval
  prompt, in the interactive TUI under `-a on-request`; the turn holds there.
  Approving resumes it with a `PostToolUse` for the same command (the payload
  has no `tool_use_id`, so the script matches on the command). **Denying —
  `n` or Esc — aborts the turn and fires nothing**, so a refused session reads
  `blocked` until its next prompt, ageing on the reader's ladder. `codex exec`
  never asks, so it never fires there.
- **Run time per event: 11–42 ms** against central (live run, both paths).
  Unreachable Redis: 1.52 s, which is `kdash-pub`'s own connect timeout.
  Worst case, a `SessionEnd` waiting out another event's lock *and* a dead
  Redis: 2.6 s — inside the 3 s clamp. Measured on kai; cleo is below.

### cleo (Windows, Git Bash) — since sprint 052

`just deploy-publisher-cleo` keeps `codex-pub.sh` and a `VERSION` stamp
current in `C:\Users\kenhi\.codex\kdeskdash-pub\`, hash-verified the same way
as the Claude files. **That directory is the opt-in**: where it is absent the
recipe skips the Codex file and says so. It was created by hand on cleo in
sprint 052. The writer is `C:\tools\bin\kdash-pub.exe`, which the script
finds on its own (`/c/tools/bin/kdash-pub.exe`); its host segment is `cleo`,
the same as `claude-pub.sh`'s.

**`hooks.json` stays a hand edit**, and editing it voids the trust given in
Codex's `/hooks`, so re-approve there afterwards. The command line, with forward
slashes and an explicit `bash.exe` for the reason in "Windows: why the hook
command names `bash.exe`":

```
C:/PROGRA~1/Git/bin/bash.exe C:/Users/kenhi/.codex/kdeskdash-pub/codex-pub.sh hook
```

Register it on `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`,
`PermissionRequest` and `Stop` with `async: true, timeout: 5`, and on
`SessionEnd` with **no** `async` and `timeout: 3`, the same events and
settings as on Linux. Add it beside any entries already there (ksitrep's), and
don't replace them.

**Measured on cleo, sprint 052.** Run under Git Bash from an ssh session, with
synthetic payloads, three runs per event:

| Case | Time |
|---|---|
| any event, Redis live | 0.8–1.2 s (the script's own forks ≈ 0.85 s) |
| any event, Redis dead | 2.3–2.7 s (the 2 s send bound + forks) |
| `SessionEnd`, Redis live | 0.87–1.03 s |
| `SessionEnd`, another event holding the lock, Redis live | 1.8 s (was 4.2 s) |
| `SessionEnd`, lock held **and** Redis dead | 3.4 s |

That is about 25–50× kai's run time per event, all of it Git Bash `fork()`. The
async events do not hold Codex up. `SessionEnd` fits the 3 s clamp in every
case where its `DEL` could land. The one case over the clamp is the double
fault, where Redis is down and the DEL fails whatever the budget. Even there the
tombstone is written before the send, so a late event still cannot resurrect
the key. The "was 4.2 s" figure is why the lock wait is now bounded by the
clock (`KDD_LOCK_WAIT_MS`, 1 s). It used to be bounded by a try count, and on
cleo each try costs about 165 ms.

### Two races, from `async`

- **SessionStart vs the first prompt** — `codex exec` fires them milliseconds
  apart. Status writes are serialised per session with a `mkdir` lock (≤ 1 s
  wait; a lock older than 5 s is abandoned and taken), and `SessionStart`
  writes no status once a turn is recorded — except on `source: resume`.
- **A late event vs `SessionEnd`** — a Stop finishing after the DEL would
  recreate the key as a ghost row for 2 h. `SessionEnd` leaves a tombstone,
  and later events for that session are dropped until a resume.

State lives in `~/.codex/kdeskdash-pub/state/sessions/` (`.live`, `.hb`, `.end`,
swept after 2 days). Tests: `tests/codex-hook-shape.sh`, ctest
`test_publisher_codex_hook`.

### Smoke test

```bash
P='/usr/local/bin/kdash-pub --app kdeskdash --stem KDASH_CLAUDE_REDIS'
codex   # start a session, send a prompt, note the session id from /status
for f in status ts started_ts model project; do
  printf '%s=%s\n' $f "$($P hget "codex:session:$(hostname -s):$SID" $f)"
done
# After it exits — SessionEnd DELs the key, so every field prints empty.
```
