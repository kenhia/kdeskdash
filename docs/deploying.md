# Deploying kdeskdash

kdeskdash ships from the homelab package store. `just publish` puts a versioned
artifact in it; a board gets *that artifact*, checksum-verified, over ssh.

This is the homelab-wide doctrine — k-homelab `docs/deploying.md` is the
authority, and kdeskdash was the last service still copying a binary straight
out of a build tree. The general shape (store on kubsdb `:4880`, `kpkg` to
publish, `latest` pointer, immutable versions, nightly mirror to the NAS) is
documented there and not repeated here. What follows is specific to kdeskdash.

## Setup, once per dev box

Two variables in `.env` (gitignored, beside `KVSCF_TOKEN`). Neither has a
default in the scripts, on purpose: a guessed hostname fails later as a
confusing `curl` error instead of here as a sentence.

```sh
KDESKDASH_STORE_URL=https://kubsdb.encke-wahoo.ts.net:4880
KDESKDASH_STORE_HOST=kubsdb     # publisher only — the host running kpkg
```

## The commands

```sh
just publish                          # release: build + publish a version
just deploy [host] [version]          # install a published version on a board
just deploy rpidash2 0.24.0-1a2b3c4   # ...an older one. This is the rollback.
just install-service [host] [version] # unit (from the artifact) + host env
just versions                         # published / cached here / running where
just published [version]              # is it already in the store? (exit code is the answer)
just published-publisher [version]    # the same question for the publisher bundle
just deploy-publisher-cleo [version]  # install a published publisher bundle on cleo
just push-dev [host]                  # dev loop — NOT a deploy, see below
```

## Why the dev box does the fetching

Every other slice of the store rollout has the target host fetch its own
artifact. The Pis do not, and that is deliberate: they are **unmanaged**. No
tailnet membership, no store URL, no credentials, nothing on the device that has
to be kept current — a dashboard whose recovery story is "carry a keyboard to
the desk it is bolted under" earns a minimal surface. So `just deploy` resolves
the version, fetches, and verifies **on the dev box**, then pushes over the ssh
that was already the deploy path.

The consequence worth knowing: a board cannot update itself, and there is no
`--from-store` mode to run on one. Deploys start from a clone.

## Versions

`scripts/version.sh` is the only place a version string is derived:

```
<VERSION file>-<short commit>[-dirty]        e.g. 0.24.0-1a2b3c4
```

The minor tracks the sprint number — bump `VERSION` in the sprint that changes
what ships. The commit is the last one touching the **payload**, not `HEAD`:

```
src/  lib/  lv_conf.h  CMakeLists.txt  cmake/
fonts/ttf/SymbolsNerdFont-Regular.ttf
deploy/kdeskdash.service  deploy/kdeskdash.env.example
scripts/deploy.sh  VERSION
```

So the version moves exactly when the shipped content does, and a sprint that
changed only docs, the publisher or the justfile reproduces the version already
in the store. That is what makes `just publish` **self-skipping** (korg WI
2801) and therefore safe to declare in `.sprint-deploy` — see below. It is the
same derivation the publisher bundle has always used, and the same rule
klaude-top adopted.

**The one gap, and its remedy.** The payload names the files that *ship*, not
the machinery that ships them, so `scripts/publish.sh`, `scripts/version.sh`
and the `justfile` are deliberately excluded (Ken's decision, 2026-09-17).
Changing **only** the build flags in publish.sh's own `cmake` invocation would
therefore alter the binary without moving the version, and `publish` would
correctly skip a build that genuinely differs. The remedy is a `VERSION` bump.
(The toolchain file and its compiler options live in `cmake/`, which *is* a
payload path, so the gap is that one invocation line.)

The recipe passes the version to CMake (`-DKD_VERSION`); CMake never derives it.
A cached CMake variable freezes at whatever it was configured with, and a stamp
that lies about the commit is worse than no stamp at all. A build configured by
hand with no flag stamps `unknown`, and `just deploy` refuses to install one.

### Publishing is self-skipping, and refuses to guess

Before building, `publish` asks the store whether it already has this version.
`scripts/store-has.sh` is that question, and it has **three** answers, because
two of them are not the same fact:

| exit | meaning | what publish does |
|---|---|---|
| 0 | present — the store has it | prints `nothing to publish: …`, exits **0** |
| 1 | absent | builds and publishes |
| 2 | could-not-ask | **refuses** (exit 1) |

`ssh … test -d` is the tempting one-liner and it is the trap: an absent
version, a downed store host, a missing host key and a refused login all exit
non-zero, and reading any of them as "absent" would republish over a store
nobody could see — a false claim about the world rather than a failed command.
So the remote answers with a **word** it prints itself, and nothing is
concluded from an exit status alone. An unset `KDESKDASH_STORE_HOST` is a
could-not-ask for the same reason, not an absence.

Exit 0 on the no-op is the shape `sprint-ship`'s Phase 7 needs: it reads a
non-zero step as a loud deploy failure, so a recipe that let `kpkg`'s
immutability guard refuse the republish would end every unrelated sprint on a
false alarm. That is why the guard's refusal — the correct *answer* — was the
wrong *shape*, and why both artifacts can now be declared unconditionally.

`publish` refuses a dirty tree, and off `main` it publishes **without** moving
the `latest` pointer — a branch commit vanishes from history at squash-merge, so
a branch build may exist in the store to prove a path but must never be what the
fleet gets when it asks for the newest.

## What is in an artifact

`artifacts/kdeskdash/<version>/`, flat, plus `SHA256SUMS`:

| file | why |
|---|---|
| `kdeskdash-aarch64-linux` | the binary, named with the target triple so a second architecture can sit beside it |
| `SymbolsNerdFont-Regular.ttf` | the icons mode is unavailable without it, so a version that cannot restore it cannot restore a board |
| `kdeskdash.service` | the unit a build was released with, which is the unit that build should run under |
| `kdeskdash.env.example` | the full-surface config reference as of that build |
| `deploy.sh` | the installer, so a version's push logic is recoverable with it |

The font is 2.4MB and byte-identical release after release, which is a real
argument for versioning it separately — and it loses to the property that one
version directory can put a board back exactly the way it was. The wire cost is
paid once: `deploy` compares checksums and only sends the font when it differs.

**Per-host env files deliberately do not ship.** `deploy/hosts/<host>.env` is
device config on its own clock, `install-service` never overwrites an installed
one, and the repo is its source of truth.

## Proving a deploy took

A health check cannot do it. The old process answers just as well — and on a
panel that is *especially* convincing, because the screen keeps showing
something plausible either way.

So `kdeskdash --version` exists, handled before DRM or evdev is touched (it has
to answer over ssh on a board whose panel is owned by the running instance).
After installing, `deploy` asks the binary on disk what it is and fails loudly
unless it matches the version that was fetched. The checksum proved the transfer;
that proves the label.

**The probe runs under `timeout -k`, and that is load-bearing.** A binary from
before sprint 024 has no `--version`: it ignores the unknown argument and
*starts the dashboard*. So the probe that exists to detect a failed install is
exactly the case that would hang on one — and leave a second instance fighting
for the panel. It will not die of `SIGTERM` while blocked in DRM init either,
hence the `-k` `SIGKILL`. On a board that has never had a 024 build, expect
`just versions` to pause ten seconds and then report it as too old to say; that
is the transition, once per board.

## `push-dev` — the labelled exception

kdeskdash cannot run on the dev box at all: no DRM panel, no touch. The board is
the only place a change can be looked at, and requiring a commit and a publish
per glance at a layout tweak would make iterating absurd. k-homelab's doctrine
draws its line at *deploys*, and dev iteration is explicitly on the other side.

`just push-dev [host]` cross-compiles this tree and pushes it to a board through
the same code path a deploy uses. What keeps it honest is the stamp: a dirty
tree builds a `-dirty` version, so `just versions` reports a board running
something that is not in the store rather than quietly implying it is.

Anything that stays on a panel should be published and deployed.

## The publisher bundle — a second artifact, on its own clock

The publishers (`publisher/claude-pub.sh`, `publisher/ghcp-pub.sh`, the two poll
units and the Copilot hook template) run on *feed hosts*, not on the panels.
k-homelab's recipes install them on every host that declares `claude-hooks`,
which as of sprint 047 means kai, kubs0, komarchy, kimac, kbook2 and thrall.
Only kai declares `kdeskdash-poll`. A release reaches those hosts through
a bump of `kdeskdash_publisher_version` and `bin/apply`, and the
intermittent ones catch up through headed-catchup when they wake. **cleo is
the exception:** k-homelab does not manage it. Sprint 047 found it still on
2.1.0 three releases later and copied 2.5.0 across by hand; since sprint 050 it
has its own recipe, below.

**Two publishers, one bundle, one clock** since sprint 038: `ghcp-pub.sh`
publishes GitHub Copilot CLI sessions to `ghcp:session:*` the way
`claude-pub.sh` publishes Claude Code sessions to `claude:session:*`. It joined
this artifact rather than getting one of its own — same feed, same transport,
same hosts, same recipe — because a second version clock would only make "which
publisher is on this host" a two-part question.

Since sprint 031 the bundle has a **prerequisite it does not carry**:
`kdash-pub`, kdashdata's publisher CLI, at `/usr/local/bin/kdash-pub` (or
`C:\tools\bin\kdash-pub.exe` on Windows). It ships as its own store artifact
from kdashdata and is installed by knarr — a separate clock again, deliberately,
because the binary belongs to the repo that owns it. A feed host without it
publishes nothing and leaves a `no-kdash-pub` breadcrumb in the publisher's
state dir. That is also why `publisher/VERSION` went to 2.0.0: this bundle can
no longer be installed by dropping the script alone. **2.1.0** is the CD-7
close-out — the publisher writes one home instead of two, and its freshness
guard reads through `kdash-pub hget` instead of a raw socket. Not an install
change, but it is the version the k-homelab pin must reach for the dual-write
to actually stop. **2.2.0** adds the second publisher (`ghcp-pub.sh` + its hook
template), which *is* an install change — a pin that stays on 2.1.0 installs no
Copilot publisher at all. It used to cross that machine boundary two interim
ways — a copy vendored into k-homelab (which went eleven days stale, k-homelab
#1313) and staging from kai's checkout (staleness traded for a checkout
dependency). Cross-machine consumption goes through the store, so:

```sh
just publish-publisher      # → artifacts/kdeskdash-publisher/<version>/
```

`artifacts/kdeskdash-publisher/<version>/`, flat, plus `SHA256SUMS`:
`claude-pub.sh`, `ghcp-pub.sh`, `ghcp-hooks.json`, `ghcp-hooks.darwin.json`,
`kdeskdash-claude-poll.service`, `kdeskdash-claude-poll.timer`, `codex-pub.sh`,
`kdeskdash-codex-poll.service`, `kdeskdash-codex-poll.timer`, and a generated
`VERSION` holding the full version string so an installed copy can say what it
is without the store path that delivered it.

`ghcp-hooks.json` is a **deliverable, not a reference fragment**, and that is
the one asymmetry between the two publishers: Claude Code hooks are merged into
a `settings.json` the host already owns (hence `settings-fragment.json`, which
does *not* ship), while a Copilot hook declaration **is** its own file in
`~/.copilot/hooks/`. There is nothing to merge it into, so the template has to
reach the host.

**Which hook file a host installs is a function of its platform** (sprint 043,
korg WI 3170). A Copilot hook command is not `$HOME`-expanded, so the file
carries absolute paths, and k-homelab's `copilot-hooks` installs it
**byte-identical** to the bundle's — that is what keeps it inside the checksum
chain. One file cannot serve two `$HOME`s, so there are two:

| Host platform (`uname -s`) | Install | Publisher path it invokes |
|---|---|---|
| `Linux` | `ghcp-hooks.json` | `/home/ken/.copilot/kdeskdash-pub/ghcp-pub.sh` |
| `Darwin` | `ghcp-hooks.darwin.json` | `/Users/ken/.copilot/kdeskdash-pub/ghcp-pub.sh` |

The darwin file is the Linux one with the path re-homed and the Windows
`powershell` variant dropped (a Mac never reads it); `publisher/tests/
ghcp-batch-shape.sh` asserts exactly that, so the two cannot drift apart on an
event name. Rendering the path at install time was the alternative, and it was
rejected because it takes the installed file out of the byte-identical chain.

**2.4.0** is the macOS release: the darwin hook file above, and `claude-pub.sh`
made portable to BSD userland — `jstr` parsed with a GNU-only sed `\|` and
published nothing at all on kimac, and `date -d` / `stat -c` now fall back to
their BSD forms.

**2.5.0** writes kdashdata CD-29's `five_hour_none` and stops copying
seven-day values into the five-hour fields when a source reports no five-hour
window (sprint 047, korg WI 4623). Until every host carrying `claude-hooks`
(and cleo, by hand) is on it, an older publisher writing after a fixed one
leaves the flag at 1 beside its copied value; CD-29 readers hide that value,
so the gap costs a gauge, never a wrong number.

**2.7.0** adds the third publisher, `codex-pub.sh`, with its own poll unit
pair (sprint 049, korg WI 4939). It writes kdashdata CD-33's `codex:limits`
from one host. It changes nothing for a host that already runs 2.6.0, but
it is an install change on the host that runs the Codex poller. No k-homelab
recipe installs it yet. Its `kdeskdash-poll` recipe is hardwired to
`claude-pub.sh`, so the fold-in is a recipe decision there.

**2.7.1** clears `state/oauth-expired` whenever a poll holds a valid token, not
only after its own refresh (sprint 050, korg WI 4793). An interactive `claude
auth login` used to leave the breadcrumb claiming an expired token forever. Not
an install change.

**2.8.0** adds `codex-pub.sh hook`, the writer of kdashdata CD-34's
`codex:session:*` (sprint 051, korg WI 5156). Nothing runs it until a host's
`~/.codex/hooks.json` registers it — ksitrep's installer composes that file,
and the host installs follow — so for every host it is not an install change
on its own. `poll` is unchanged.

**The version is not the dashboard's.** The publisher changes on its own clock,
so its version is `<publisher/VERSION>-<short sha of the last commit touching
the payload>` (e.g. `1.0.0-47f7c49`). Scoping the sha to the payload files —
rather than HEAD — means the version moves exactly when the shipped content
does: a publisher change can never leave `latest` silently stale, and
republishing an *unchanged* publisher reproduces a version the store already
has. `kpkg` would refuse it, which is the correct answer ("already published")
in the wrong shape — so since WI 2801 the recipe asks first, via the same
three-outcome predicate the dashboard uses, and answers `nothing to publish`
with exit 0. `scripts/version-publisher.sh` is the one place that version is
derived. Bump the `publisher/VERSION` base when
the publisher's contract meaningfully changes; forgetting to is harmless,
because the sha moves regardless.

The off-`main` rule is the dashboard's: a branch publish never moves `latest`.

### cleo: `just deploy-publisher-cleo`

cleo is the one feed host no k-homelab recipe reaches, and nothing told anyone
when it fell behind (korg WI 4651). Ken's ruling there: **this repo owns keeping
it current**, the way kdashdata once installed kdash-pub on cleo from its own
justfile. So `.sprint-deploy` runs it on every sprint, straight after
`publish-publisher`:

```sh
just deploy-publisher-cleo            # the newest published (latest)
just deploy-publisher-cleo 2.7.0-0e2457f   # a named one — the rollback
```

It is `scripts/deploy.sh publisher-windows kenhi@cleo`, and like the panel
deploy it installs **the published artifact**, fetched into
`.deploy-cache/kdeskdash-publisher/<version>/` and checked against
`SHA256SUMS`, never this checkout. What it does on cleo:

- **Two install sets, each with its own `VERSION` stamp.** `claude-pub.sh`
  goes to `C:\Users\kenhi\.claude\kdeskdash-pub\`, and since sprint 052
  (korg WI 5163) `codex-pub.sh` goes to `C:\Users\kenhi\.codex\kdeskdash-pub\`.
  That is everything cleo runs from the bundle. `poll-hidden.vbs`, the
  scheduled task and every `hooks.json` are hand installs (`publisher/README.md`)
  and are not in the bundle. A missing Claude directory is **refused**, with a
  pointer there, rather than half-installed. A missing Codex directory is
  **skipped** with a line saying so: a host without Codex is a legitimate host.
  Neither directory is created by the recipe.
- **The answer comes back as output, never as an exit code.** cleo's ssh shell is
  PowerShell, and it turns any non-zero exit of the inner `pwsh` into 1
  (measured in sprint 052). A distinct code for "no directory" therefore never
  arrived, and the refusal above used to read as "is it awake?".
- **Hashes first, per set.** If a set's files already match, it says so and moves on —
  which is what makes it safe to declare unconditionally, like the publish.
- **Staged, checked, swapped, re-checked.** scp to `<name>.new`, PowerShell
  hashes the staged files against the artifact's sums (a mismatch deletes them
  and swaps nothing), then renames them over the old ones — retrying for a few
  seconds, because a hook running the old script holds it open — and hashes the
  installed files again. The final line is cleo's own reading, not ours.
- **No quoting crosses the ssh boundary.** cleo's ssh shell is PowerShell, which
  parses the whole command string; every script goes as `-EncodedCommand`
  (UTF-16LE, base64). Keep those scripts ASCII.
- **cleo asleep is a loud failure, not a skip.** ssh is BatchMode with a 15 s
  connect timeout and the step exits non-zero naming the host, with nothing
  changed. Silence is how it fell three releases behind; a red Phase 7 step is
  the signal to run it again once cleo is awake.

Proven live in sprint 050: it moved cleo from `2.6.0-09bf6c9` to
`2.7.0-0e2457f` (only `VERSION` differed — 049 did not touch
`claude-pub.sh`), and a second run reported the hashes matching.

Nothing here touches the panels. The consuming side — installing from the
store, retiring the vendored copy and the checkout staging — is k-homelab's
(its WI #1324).
