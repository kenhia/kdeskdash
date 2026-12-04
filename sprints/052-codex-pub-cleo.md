# Sprint 052 — cleo's release path for `codex-pub.sh`

**Proposal:** korg:5178.
**Covers:** WI 5163 (Ken chose option (a) on 2026-12-04, recorded in WI comment 5321).
**Branch:** `052-codex-pub-cleo`, off `8a9174c`.

Run as karc leg `kdeskdash-931c28` on kai, overseen. Ken's OK covers putting
`codex-pub.sh` and its `VERSION` on cleo under
`%USERPROFILE%\.codex\kdeskdash-pub\`, and creating that directory for the
first install. It does **not** cover cleo's `hooks.json` or `config.toml`,
which nobody touched. It does not cover anything else on cleo, any install on
kai or kubs0, or any credential.

## Premise check

- **WI 5163: the premise holds.** `deploy.sh publisher-windows` carried
  `files=(claude-pub.sh VERSION)` into `.claude\kdeskdash-pub` only. Probed
  from kai, the host that runs the deploy: cleo had `C:\Users\kenhi\.codex`,
  `hooks.json`, `C:\tools\bin\kdash-pub.exe` and Git Bash, and had **no**
  `.codex\kdeskdash-pub`.
- **The carried-forward statusless-record edge: holds.** `SessionStart` after a
  recorded turn wrote `host project cwd ts` with no `status`, and the test
  asserted exactly that batch.

## Decisions

- **Two install sets, not one longer file list.** Each set is a directory with
  its own files and its own `VERSION`. `install_set <required> <dir> <files…>`
  hashes, stages, verifies, swaps and re-verifies, the same as before.
  `.claude` is required and its absence still refuses. `.codex` is optional and
  its absence is skipped with a line saying so. A recipe that refuses cleo for
  not running Codex would refuse a legitimate host.
- **Neither set creates its directory.** The directory is the opt-in, and on
  cleo it was the one-time hand step below.
- **`codex-pub.sh` and `VERSION` only.** cleo runs the hook and not the `poll`
  timer: limits have one writer, kai (sprint 049).
- **VERSION 2.8.0 → 2.8.1.** The script changed (two fixes below). This follows
  050's fix-sized bump (2.7.0 → 2.7.1).

## What shipped

- `scripts/deploy.sh publisher-windows` handles two sets, as above.
- **Repaired in passing, in the same file.** The "no directory" answer now comes
  back as **output** (`NO-DIR`, exit 0), not as exit 3. cleo's ssh shell is
  PowerShell, and it turns any non-zero exit of the inner `pwsh` into **1**
  (measured: `exit 3` arrived as rc 1). So the old refusal for a missing Claude
  directory could never fire, and it would have said "is it awake?" instead.
  The first live run here hit the same bug on the Codex set and reported cleo
  as unreachable.
- `codex-pub.sh`:
  - **The statusless-record edge (from 051's review, korg:5158 comment 5304).**
    `SessionStart` writes **nothing** once a turn is recorded. Before, it wrote
    a no-`status` HSET that created a hash readers reject whenever the turn's
    own write had failed. Test: `codex-hook-shape.sh` now expects an empty batch
    after a prompt, and after a finished turn.
  - **Lock wait bounded by the clock, not a try count** (`KDD_LOCK_WAIT_MS`,
    default 1000). The comment already said "give up waiting after ~1 s", and
    on Linux 20 × 0.05 s gave that. On cleo each try forks `mkdir`, `stat`,
    `date` and `sleep`, about 165 ms, so 20 tries took 3.3 s. A `SessionEnd`
    behind a held lock then took **4.2 s with Redis up**, past Codex's 3 s
    clamp, and its DEL never landed. `EPOCHREALTIME` is a bash 5 builtin, so it
    reads the clock without a fork. `KDD_LOCK_TRIES=20` stays as a backstop for
    a bash without it. Test: a held lock with a 200 ms budget must give up in
    under 700 ms and still DEL. It failed at 1093 ms before the fix.
- `publisher/README.md` has a new cleo subsection in the Codex hook section,
  with the exact `hooks.json` line, its events and the timings. Its two stale
  "carries only `claude-pub.sh`" lines are corrected.
- `docs/deploying.md` (cleo section) and the `deploy-publisher-cleo` comment in
  the justfile are updated to match.

## On cleo: the one-time step and the first install

1. `just deploy-publisher-cleo` **before** the directory existed, to prove the
   gate. The first attempt hit the exit-code bug above. After the repair it
   printed the Claude set as already current (`2.8.0-70e4e24`; the first
   attempt had already moved it up from 2.7.1), then
   `kenhi@cleo has no ~/.codex/kdeskdash-pub — skipped codex-pub.sh VERSION`.
   rc 0.
2. **The one-time step:** `New-Item -ItemType Directory` for
   `C:\Users\kenhi\.codex\kdeskdash-pub`, over ssh, as `-EncodedCommand`.
3. `just deploy-publisher-cleo`:
   `deployed kdeskdash-publisher 2.8.0-70e4e24 to kenhi@cleo:~/.codex/kdeskdash-pub (hashes verified on kenhi@cleo)`.
   A second run reported both sets matching.

That installed the **published** 2.8.0, the version the store has. 2.8.1,
which carries both fixes, reaches cleo at ship, through
`publish-publisher` → `deploy-publisher-cleo` in `.sprint-deploy`.

## Run time against the 3 s clamp (a triggered test, not a soak)

Measured on cleo under `C:\Program Files\Git\bin\bash.exe`, started over ssh.
The payloads were synthetic, with a synthetic UUIDv7 session id and a scratch
state dir, three runs per event. Each live run ended in `SessionEnd`, and a
follow-up `hget` read the key as gone. The harness was in
`%LOCALAPPDATA%\Temp\kd052`, deleted afterwards. "Dead Redis" means
`KDASH_CLAUDE_REDIS=10.255.255.1:6379`, kdash-pub's own override.

| Case | Installed 2.8.0 | Branch (2.8.1) |
|---|---|---|
| each event, Redis live | 0.79–1.23 s | — |
| each event, Redis dead | 2.37–2.70 s | 2.33–2.67 s |
| throttled `PostToolUse` (no send at all) | 0.85 s | 0.87 s |
| `SessionEnd`, Redis live | 0.87–1.03 s | — |
| `SessionEnd`, lock held, Redis live | **4.2 s** | **1.8 s** |
| `SessionEnd`, lock held, Redis dead | 5.6–5.7 s | 3.4 s |

In the live run the statuses read back as written: `awaiting`, `working`,
`blocked`, `working` (the approved command's PostToolUse), `awaiting`, then
gone. The key's host segment is `cleo`, the same as `claude-pub.sh`'s.

**SessionEnd fits 3 s in every case where its DEL could land.** The one case
over the clamp is the double fault, where Redis is dead and the DEL fails
whatever the budget. The tombstone is written before the send, so a late event
still cannot resurrect the key. No change to the 3 s contract is proposed.

## For Ken: the `hooks.json` hand step

In `C:\Users\kenhi\.codex\hooks.json`, next to the entries already there:

```
C:/PROGRA~1/Git/bin/bash.exe C:/Users/kenhi/.codex/kdeskdash-pub/codex-pub.sh hook
```

- On `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`,
  `PermissionRequest` and `Stop`, use `async: true, timeout: 5`.
- On `SessionEnd`, leave out `async` and use `timeout: 3`.

Then re-approve in Codex's `/hooks`.

## Follow-ups

- **Re-pinning kai and kubs0 to 2.8.1 is k-homelab's**, and not done here. Both
  fixes are in `codex-pub.sh`, so the publisher version moves.

## Deployed

2026-12-04, about 13:40 PST, from merged `main` at `38a1161` (PR #62). This was
the ship turn of karc leg `kdeskdash-931c28`, cleared by the overseer in
korg:5178 comment 5324.

- **`deploy-panels`** published `kdeskdash 0.28.0-38a1161`. `scripts/deploy.sh`
  is part of the panel payload, so the version moved; the binary is
  functionally unchanged. `just deploy` installed it on **rpidash2** and
  **rpidash3**, and both reported reaching it. `just versions` shows both boards
  on `kdeskdash 0.28.0-38a1161`, both units are `active`, and `kddss` saved a
  frame from each.
- **`recipe: publish-publisher`** published `kdeskdash-publisher 2.8.1-38a1161`,
  and `latest` points to it.
- **`recipe: deploy-publisher-cleo`** moved both of cleo's sets to
  `2.8.1-38a1161`, hashes verified on cleo. A second run reported both sets
  matching. As an extra check, cleo's `codex-pub.sh` sha256 (`742bd58e…`)
  equals `main`'s.
- **Not deployed:** kai and kubs0 still have their old `codex-pub.sh`.
  Re-pinning them to 2.8.1 is k-homelab's install and needs Ken's OK; the
  overseer is asking him. cleo's `hooks.json` is not edited yet. That is Ken's
  hand step, and the sprint record above gives the exact line.
