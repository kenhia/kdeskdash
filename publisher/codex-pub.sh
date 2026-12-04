#!/bin/bash
# codex-pub.sh — kdeskdash Codex publisher: usage limits and live sessions.
#
# The sibling of claude-pub.sh, not a fork of it: same transport (`kdash-pub`
# at its fleet-installed absolute path, batch mode), same fire-and-forget
# posture. Two modes, two contracts:
#
#   poll   kdashdata CD-33, contracts/schemas/codex-limits.schema.json
#          codex:limits              HASH, no TTL, on KDASH_CENTRAL_REDIS
#   hook   kdashdata CD-34, contracts/schemas/codex-session.schema.json
#          codex:session:<host>:<sid> HASH, TTL 7200 s, on KDASH_CLAUDE_REDIS
#          (the registry's row: all three session families on one handle)
#
# Usage:  codex-pub.sh poll        no stdin; one observation, one HSET
#         codex-pub.sh hook        stdin = one Codex hook payload (see the
#                                  "hook mode" section below)
#
# ======================== poll mode ========================
#
# Limits are account-wide, so ONE host runs this (kai, sprint 049). More
# writers would add freshness, not coverage — and the guard below means a
# second one can never publish over a newer reading anyway.
#
# SOURCES, measured on codex-cli 0.171.0 on kai (sprint 049):
#   * `codex app-server` JSON-RPC `account/rateLimits/read`. [experimental] in
#     Codex's own help, but the only source that works with no session running:
#     ~0.75 s, authenticated by Codex itself — this script never reads
#     auth.json. Logged out it answers a JSON-RPC error ("codex account
#     authentication required to read rate limits") in ~0.07 s, and that is
#     NOT a zero reading: nothing is published and the last one ages.
#     source=app-server.
#   * Fallback: the newest rollout's last `token_count` event, whose
#     `rate_limits` is the same snapshot in snake_case. Fresh only while a
#     session runs, so it is published with ITS OWN timestamp as updated_at —
#     an old rollout reads stale on the panel, never fresh. source=rollout.
#
# WINDOWS ARE KEYED BY LENGTH, never by slot (CD-33). On Ken's Pro (`prolite`)
# plan the PRIMARY slot holds the 10080-minute window and secondary is null:
# that is a seven-day reading with five_hour_none=1, not a five-hour one.
# A sample with no 10080-minute window is incomplete and publishes nothing.
#
# The app-server exits on stdin EOF before it answers, so a plain pipe loses
# the reply; the exchange runs as a coproc whose stdin stays open until the
# answer to request 2 arrives.
#
# Exit is always 0 — a timer unit that fails on a dead Redis is noise.

LC_ALL=C
export LC_ALL

# The publisher CLI, at the fleet-installed absolute path (kdashdata CD-13).
KDD_PUB_BIN="${KDD_PUB_BIN:-}"
if [ -z "$KDD_PUB_BIN" ]; then
  for _kdd_c in /usr/local/bin/kdash-pub /c/tools/bin/kdash-pub.exe ; do
    [ -x "$_kdd_c" ] && { KDD_PUB_BIN="$_kdd_c" ; break ; }
  done
fi
[ -x "$KDD_PUB_BIN" ] || KDD_PUB_BIN=""

# The registry puts codex:limits on central, beside claude:limits (CD-33).
KDD_STEM="${KDD_STEM:-KDASH_CENTRAL_REDIS}"

KDD_POLL_EXPECT_S=300   # the 5-minute timer; published as expected_refresh_s
KDD_RPC_TIMEOUT_S=20    # whole app-server exchange, start to answer

STATE_DIR="${KDD_STATE_DIR:-${HOME}/.codex/kdeskdash-pub/state}"
CODEX_DIR="${CODEX_HOME:-${HOME}/.codex}"

# ---------- tiny JSON helpers (flat fields on a single-line document) ----------
#
# FIRST match, minimally unescaped — ghcp-pub.sh's reasoning, and it matters
# more here: a hook payload's tail is cargo (`prompt`, `tool_input`,
# `last_assistant_message`), every field this script reads is top-level and
# comes first, and a quote inside a string value is escaped, so `"cwd":` in a
# prompt can never match. Unescaping turns a Windows cwd's `D:\\src` back into
# `D:\src`.
jstr() {
  printf '%s' "$1" \
    | grep -oE "\"$2\"[[:space:]]*:[[:space:]]*\"([^\"\\\\]|\\\\.)*\"" \
    | head -n1 \
    | sed -e 's/^[^:]*:[[:space:]]*"//' -e 's/"$//' \
          -e 's/\\"/"/g' -e 's/\\\\/\\/g' -e 's/\\\//\//g'
}

jnum() {
  printf '%s' "$1" | sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9][0-9.]*\).*/\1/p' | head -n1
}

token() { printf '%s' "$1" | tr -cd 'A-Za-z0-9._-' | cut -c1-63; }

# iso_epoch <iso8601>: epoch seconds, or nothing (GNU date, then BSD date).
iso_epoch() {
  local s="$1" z
  [ -n "$s" ] || return 0
  date -u -d "$s" +%s 2>/dev/null | tr -cd '0-9' && [ "${PIPESTATUS[0]}" -eq 0 ] && return 0
  s=$(printf '%s' "$s" | sed -E 's/\.[0-9]+//')
  case "$s" in
    *Z) z=+0000; s=${s%Z} ;;
    *) z=+0000 ;;
  esac
  date -j -u -f '%Y-%m-%dT%H:%M:%S%z' "$s$z" +%s 2>/dev/null | tr -cd '0-9'
}

mtime() { { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; } | tr -cd '0-9'; }

bounded() {
  if command -v timeout >/dev/null 2>&1; then timeout "$@"; else shift; "$@"; fi
}

HOST=$(token "${HOSTNAME:-${COMPUTERNAME:-$(hostname 2>/dev/null)}}")
HOST="${HOST%%.*}"
[ -n "$HOST" ] || HOST=unknown
NOW=$(date +%s)
mkdir -p "$STATE_DIR" 2>/dev/null

# Breadcrumbs, one file each, overwritten: a human can see why the gauge is
# stale without a journal, and a success clears them.
crumb() { printf '%s as of %s\n' "$2" "$NOW" > "${STATE_DIR}/$1" 2>/dev/null; }

# ---------- the sample ----------
#
# windows <snapshot-json> <pct-key> <mins-key> <reset-key>: fills P_* from the
# primary and secondary objects of one rate-limit snapshot, by duration. Both
# spellings come through here — app-server's camelCase and the rollout's
# snake_case — so the keys are arguments. Returns non-zero for an incomplete
# sample (no seven-day window), which publishes nothing.
P_FHN="" ; P_FH="" ; P_FHR="" ; P_SD="" ; P_SDR="" ; P_PLAN="" ; P_T="" ; P_SRC=""
windows() {
  local snap="$1" slot obj mins pct rst
  P_FHN=1 ; P_FH=0 ; P_FHR=0 ; P_SD="" ; P_SDR=0
  for slot in primary secondary; do
    obj=$(printf '%s' "$snap" | grep -oE "\"$slot\":\\{[^{}]*\\}" | head -n1)
    [ -n "$obj" ] || continue          # null slot, or absent
    mins=$(jnum "$obj" "$3") ; pct=$(jnum "$obj" "$2") ; rst=$(jnum "$obj" "$4")
    [ -n "$pct" ] || continue
    rst="${rst%%.*}"
    case "$mins" in
      300)   P_FHN=0 ; P_FH="$pct" ; P_FHR="${rst:-0}" ;;
      10080) P_SD="$pct" ; P_SDR="${rst:-0}" ;;
    esac                                # any other length: not in v1's projection
  done
  [ -n "$P_SD" ] || return 1
  P_PLAN=$(jstr "$snap" "$5")
  return 0
}

codex_bin() {
  local c
  for c in "${KDD_CODEX_BIN:-}" "$(command -v codex 2>/dev/null)" \
           "${HOME}/.local/bin/codex" /usr/local/bin/codex ; do
    [ -n "$c" ] && [ -x "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# The rateLimits object, bounded: everything after `"rateLimits":{` up to the
# by-id map (the same snapshot again, which must not be read twice) or the end.
from_app_server() {
  local bin line resp snap
  bin=$(codex_bin) || { crumb codex-missing "no codex binary found"; return 1; }
  rm -f "${STATE_DIR}/codex-missing"
  coproc CX { cd "${TMPDIR:-/tmp}" && bounded "$KDD_RPC_TIMEOUT_S" "$bin" app-server 2>/dev/null; }
  local pid="$CX_PID" wfd="${CX[1]}"
  printf '%s\n' \
    '{"id":1,"method":"initialize","params":{"clientInfo":{"name":"kdeskdash-codex-pub","version":"1"},"capabilities":{"experimentalApi":true}}}' \
    '{"method":"initialized"}' \
    '{"id":2,"method":"account/rateLimits/read"}' >&"$wfd" 2>/dev/null
  while IFS= read -r -t "$KDD_RPC_TIMEOUT_S" line <&"${CX[0]}"; do
    # Key order is the server's, not ours: a result line leads with "id", an
    # error line ends with it (`{"error":{…},"id":2}`, measured logged out).
    case "$line" in
      '{"method"'*) ;;                                  # a notification
      *'"id":2,'*|*'"id":2}') resp="$line" ; break ;;
    esac
  done
  exec {wfd}>&- 2>/dev/null
  kill "$pid" 2>/dev/null ; wait "$pid" 2>/dev/null
  case "$resp" in
    *'"error"'*)
      crumb app-server-error "$(jstr "$resp" message)" ; return 1 ;;
    *'"rateLimits":{'*) ;;
    *) crumb app-server-error "no answer to account/rateLimits/read" ; return 1 ;;
  esac
  snap="${resp#*\"rateLimits\":\{}"
  snap="${snap%%\"rateLimitsByLimitId\"*}"
  windows "$snap" usedPercent windowDurationMins resetsAt planType || {
    crumb app-server-error "sample has no 10080-minute window" ; return 1 ; }
  rm -f "${STATE_DIR}/app-server-error"
  P_T="$NOW" ; P_SRC=app-server
  return 0
}

# Newest rollout by name (they are named by start time), then its last
# token_count event that carries rate_limits.
from_rollout() {
  local f rec snap t
  f=$(ls -1 "${CODEX_DIR}"/sessions/*/*/*/rollout-*.jsonl 2>/dev/null | sort | tail -n1)
  [ -n "$f" ] && [ -f "$f" ] || return 1
  rec=$(grep '"type":"token_count"' "$f" 2>/dev/null | grep '"rate_limits":{' | tail -n1)
  [ -n "$rec" ] || return 1
  t=$(iso_epoch "$(jstr "$rec" timestamp)")
  [ -n "$t" ] || return 1
  snap="${rec#*\"rate_limits\":\{}"
  windows "$snap" used_percent window_minutes resets_at plan_type || return 1
  P_T="$t" ; P_SRC=rollout
  return 0
}

# ---------- publish ----------

# The stored observation stamp, empty when absent or unreachable — on which the
# guard publishes (the same benign failure as claude-pub.sh's stored_epoch).
stored_epoch() {
  [ -n "$KDD_PUB_BIN" ] || return 0
  "$KDD_PUB_BIN" --app kdeskdash --stem "$KDD_STEM" --best-effort \
    hget codex:limits updated_at 2>/dev/null | tr -cd '0-9'
}

poll_mode() {
  local prev batch
  from_app_server || from_rollout || exit 0
  [ -n "$KDD_PUB_BIN" ] || { crumb no-kdash-pub "no kdash-pub at /usr/local/bin or /c/tools/bin"; exit 0; }

  # Never publish over a newer (or the same) observation: republishing a
  # sample must not advance updated_at (CD-33), and an old rollout must never
  # replace a fresher app-server reading.
  prev=$(stored_epoch)
  [ -z "$prev" ] || [ "$prev" -lt "$P_T" ] || exit 0

  # Every required field in one HSET (CD-33). With no 300-minute window the
  # five-hour pair is written as zeros alongside the flag, replacing any
  # earlier five-hour reading.
  batch="hset"$'\t'"codex:limits"
  batch+=$'\t'"five_hour_none"$'\t'"$P_FHN"
  batch+=$'\t'"five_hour_pct"$'\t'"$P_FH"
  batch+=$'\t'"five_hour_resets_at"$'\t'"$P_FHR"
  batch+=$'\t'"seven_day_pct"$'\t'"$P_SD"
  batch+=$'\t'"seven_day_resets_at"$'\t'"$P_SDR"
  batch+=$'\t'"updated_at"$'\t'"$P_T"
  batch+=$'\t'"expected_refresh_s"$'\t'"$KDD_POLL_EXPECT_S"
  batch+=$'\t'"host"$'\t'"$HOST"
  batch+=$'\t'"source"$'\t'"$P_SRC"
  [ -n "$P_PLAN" ] && batch+=$'\t'"plan_type"$'\t'"$(token "$P_PLAN")"
  printf '%s\n' "$batch" | "$KDD_PUB_BIN" --app kdeskdash \
    --stem "$KDD_STEM" --best-effort batch >/dev/null 2>&1
}

# ======================== hook mode ========================
#
# One Codex hook payload on stdin -> one write to codex:session:<host>:<sid>.
# The event name is IN the payload (`hook_event_name`), as Claude Code's is
# and Copilot's is not, so one hooks.json command line serves every event:
#
#   /home/ken/.codex/kdeskdash-pub/codex-pub.sh hook
#
# What each event writes (CD-34, measured on codex-cli 0.173.0 in a scratch
# CODEX_HOME, kdashdata sprint 031 and this repo's sprint 051):
#
#   SessionStart       awaiting — nothing has been asked yet; fires again on
#                      resume. Once a turn is recorded it writes nothing at
#                      all (not even host/cwd/ts): never overrides a status.
#   UserPromptSubmit   working
#   Stop               awaiting — a ROOT turn ended; Codex has the turn-end
#                      event Copilot lacks, so a waiting session says so
#   PreToolUse /       ts only, throttled to one write per 2 min, so a long
#     PostToolUse      turn never greys on the panel
#   SessionEnd         DEL, synchronously inside Codex's 3 s clamp
#   PermissionRequest  blocked — measured firing in sprint 051 (codex-cli
#                      0.173.0, interactive TUI, `-a on-request`, a scratch
#                      CODEX_HOME whose model provider was a local stub): it
#                      fires after PreToolUse and BEFORE the approval prompt,
#                      the turn holds there, and approving resumes it with a
#                      PostToolUse for the same command. That PostToolUse
#                      writes `working` again; Stop and the next prompt clear
#                      it too. Denying (`n` or Esc) ABORTS the turn and fires
#                      nothing at all — no PostToolUse, no Stop — so a refused
#                      session keeps reading `blocked` until its next prompt,
#                      and ages on the reader's ladder like any other record.
#                      `codex exec` never asks, so never fires it.
#   anything else      nothing (SubagentStart/Stop, Pre/PostCompact, …)
#
# No payload carries a timestamp, so `ts` is this script's clock. `started_ts`
# is the UUIDv7 session id's millisecond prefix / 1000 — it survives resume and
# needs no state file. `model` is Codex's id, verbatim. No `title`: Codex has
# none, and a synthesised one would be indistinguishable from a real one.
#
# SUBAGENT TURNS ARE NOT THE SESSION. A payload carrying `agent_id` or
# `agent_transcript_path`, or whose `root_turn_id` differs from its `turn_id`,
# is a spawned worker's and is dropped — its Stop must not flip the parent to
# `awaiting`. A Stop is also checked against the rollout tail, the second test
# ksitrep's Codex hook applies (korg:4797 comment 4908: a guardian-review
# thread's turns carry root_turn_id != turn_id there, not in the payload).
#
# TWO RACES, both a consequence of hooks being declared `async`, so that a
# dead Redis can never hold up a turn. Codex does not wait for an async hook,
# so two events of one session can be in flight together:
#
#   * SessionStart vs the first prompt. `codex exec` fires them milliseconds
#     apart; an `awaiting` landing after the `working` would show a busy
#     session as waiting until its turn ends. So status writes are serialised
#     per session (a mkdir lock), and SessionStart writes no status once a
#     turn has been recorded.
#   * A late event vs SessionEnd. A Stop finishing after the DEL would recreate
#     the key and leave a ghost row for the 2 h TTL. SessionEnd leaves a
#     tombstone, and every later event for that session is dropped — except a
#     SessionStart whose `source` is `resume`, which is the session coming back.
#
# Tool events never write a record that does not already exist on this host's
# say-so (the `.live` marker): a ts-only HSET on a missing key creates a hash
# with no `status`, which CD-34's readers reject outright.
#
# Sends are SYNCHRONOUS, bounded at KDD_HOOK_SEND_S. Codex does not wait on
# an async hook anyway, and SessionEnd's is the one it does wait on (3 s).
# A backgrounded sender would be cut off by `codex exec` exiting, which
# cancels a background hook.
#
# stdout is `{}`: the reply Codex reads from a hook, and the one measured
# harmless on every event (kdashdata sprint 031's probe, ksitrep's hook).

KDD_SESSION_STEM="${KDD_SESSION_STEM:-KDASH_CLAUDE_REDIS}"
KDD_TTL_S=7200
KDD_HEARTBEAT_MIN_S=120
KDD_HOOK_SEND_S=2
KDD_TS_MAX=100000000000     # the schema's bound: 1e11 s, the year 5138
KDD_LOCK_WAIT_MS="${KDD_LOCK_WAIT_MS:-1000}"
                            # give up waiting for another event's lock after
                            # this long, by the CLOCK: a SessionEnd behind a
                            # held lock AND a dead Redis (kdash-pub connects
                            # for 1.5 s) still fits 3 s on Linux. A try count
                            # did not: Git Bash forks make a retry ~165 ms on
                            # cleo, so 20 tries were 3.3 s (sprint 052).
KDD_LOCK_TRIES=20           # backstop only, for a bash with no EPOCHREALTIME
KDD_LOCK_STALE_S=5          # a holder killed mid-write leaves its lock

SESS_DIR="${STATE_DIR}/sessions"

BATCH=""
cmd() {
  local a first=1
  for a in "$@"; do
    a="${a//[$'\t\r\n']/}"   # the batch format's only delimiters
    if [ "$first" = 1 ]; then BATCH+="$a" ; first=0 ; else BATCH+=$'\t'"$a" ; fi
  done
  BATCH+=$'\n'
}

send() {
  [ -n "$BATCH" ] || return 0
  if [ -z "$KDD_PUB_BIN" ]; then
    crumb no-kdash-pub "no kdash-pub at /usr/local/bin or /c/tools/bin"
    BATCH="" ; return 0
  fi
  printf '%s' "$BATCH" | bounded "$KDD_HOOK_SEND_S" "$KDD_PUB_BIN" \
    --app kdeskdash --stem "$KDD_SESSION_STEM" --best-effort batch >/dev/null 2>&1
  BATCH=""
}

project_of() {
  local p="$1"
  p="${p%[/\\]}"
  p="${p##*[/\\]}"
  printf '%s' "${p:-?}"
}

# started_of <uuidv7>: unix seconds from the id's 48-bit millisecond prefix,
# or nothing for an id that is not a v7 UUID (the field is then omitted, never
# guessed).
started_of() {
  local id="$1" ms
  case "$id" in
    [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-7*) ;;
    *) return 0 ;;
  esac
  ms=$(( 16#${id:0:8}${id:9:4} ))
  ms=$(( ms / 1000 ))
  [ "$ms" -gt 0 ] && [ "$ms" -le "$KDD_TS_MAX" ] && printf '%s' "$ms"
}

# cmd_sum <payload>: a short digest of tool_input.command — the first
# "command" in a tool payload, since no top-level field carries that name.
# PermissionRequest's tool_input adds a `description` that PostToolUse's
# lacks (measured), so the command alone is what the two share.
cmd_sum() { jstr "$1" command | cksum | tr -cd '0-9 ' | cut -d' ' -f1; }

LOCK_HELD=""
lock_take() {
  local d="${SESS_DIR}/$1.lock" i=0 m until=""
  # EPOCHREALTIME is a bash 5 builtin: the clock without a fork.
  [ -n "${EPOCHREALTIME:-}" ] && until=$(( ${EPOCHREALTIME/[.,]/} + KDD_LOCK_WAIT_MS * 1000 ))
  while ! mkdir "$d" 2>/dev/null; do
    m=$(mtime "$d")
    if [ -n "$m" ] && [ $(( $(date +%s) - m )) -gt "$KDD_LOCK_STALE_S" ]; then
      rmdir "$d" 2>/dev/null ; continue
    fi
    [ -d "$SESS_DIR" ] || return 1          # nowhere to lock: go unserialised
    i=$((i + 1)) ; [ "$i" -le "$KDD_LOCK_TRIES" ] || return 1
    [ -z "$until" ] || [ "${EPOCHREALTIME/[.,]/}" -lt "$until" ] || return 1
    sleep 0.05
  done
  LOCK_HELD="$d"
}
lock_drop() { [ -n "$LOCK_HELD" ] && rmdir "$LOCK_HELD" 2>/dev/null ; LOCK_HELD="" ; }

# is_subagent <payload>: the payload test, and for Stop the rollout test.
is_subagent() {
  local json="$1" turn root tp line
  [ -n "$(jstr "$json" agent_id)" ] && return 0
  [ -n "$(jstr "$json" agent_transcript_path)" ] && return 0
  turn=$(jstr "$json" turn_id) ; root=$(jstr "$json" root_turn_id)
  [ -n "$root" ] && [ -n "$turn" ] && [ "$root" != "$turn" ] && return 0
  [ "$(jstr "$json" hook_event_name)" = Stop ] && [ -n "$turn" ] || return 1
  tp=$(jstr "$json" transcript_path)
  [ -n "$tp" ] && [ -f "$tp" ] || return 1     # still flushing: treat as root
  line=$(tail -c 262144 "$tp" 2>/dev/null | grep -F "\"turn_id\":\"$turn\"" \
           | grep -o '"root_turn_id":"[^"]*"' | head -n1)
  root="${line#*:\"}" ; root="${root%\"}"
  [ -n "$root" ] && [ "$root" != "$turn" ]
}

hook_mode() {
  local json event raw sid key cwd project model started marker
  json=$(cat)
  printf '{}\n'
  event=$(jstr "$json" hook_event_name)
  raw=$(jstr "$json" session_id)
  sid=$(token "$raw")
  [ -n "$event" ] && [ -n "$sid" ] || return 0
  key="codex:session:${HOST}:${sid}"
  mkdir -p "$SESS_DIR" 2>/dev/null

  case "$event" in
    SessionStart|UserPromptSubmit|Stop|SessionEnd|PreToolUse|PostToolUse) ;;
    PermissionRequest) ;;
    *) return 0 ;;
  esac
  is_subagent "$json" && return 0

  # Keepalive fast path: the hottest event, and it pays for only what it needs.
  # The one tool event that is NOT a keepalive is the PostToolUse of the
  # command a PermissionRequest blocked on: that is the answer resuming the
  # turn, and it falls through to the status write below.
  case "$event" in
    PreToolUse|PostToolUse)
      [ -f "${SESS_DIR}/${sid}.live" ] && [ ! -f "${SESS_DIR}/${sid}.end" ] || return 0
      if [ "$event" = PostToolUse ] \
         && [ "$(cat "${SESS_DIR}/${sid}.live" 2>/dev/null)" = "blocked $(cmd_sum "$json")" ]; then
        event=Resumed
      fi
    ;;
  esac
  case "$event" in
    PreToolUse|PostToolUse)
      local hb
      hb=$(cat "${SESS_DIR}/${sid}.hb" 2>/dev/null | tr -cd '0-9')
      [ -n "$hb" ] && [ $((NOW - hb)) -lt "$KDD_HEARTBEAT_MIN_S" ] && return 0
      printf '%s' "$NOW" > "${SESS_DIR}/${sid}.hb" 2>/dev/null
      cmd hset "$key" ts "$NOW"
      cmd expire "$key" "$KDD_TTL_S"   # the TTL is on the hash: re-arm it
      send
      return 0
      ;;
  esac

  lock_take "$sid"
  trap lock_drop EXIT

  if [ "$event" = SessionEnd ]; then
    : > "${SESS_DIR}/${sid}.end" 2>/dev/null
    rm -f "${SESS_DIR}/${sid}.live" "${SESS_DIR}/${sid}.hb" 2>/dev/null
    cmd del "$key"
    send
    lock_drop
    find "$SESS_DIR" -type f -mtime +2 -delete 2>/dev/null
    return 0
  fi

  if [ -f "${SESS_DIR}/${sid}.end" ]; then
    [ "$event" = SessionStart ] && [ "$(jstr "$json" source)" = resume ] || return 0
    rm -f "${SESS_DIR}/${sid}.end" 2>/dev/null
  fi

  cwd=$(jstr "$json" cwd)
  project=$(project_of "$cwd")
  model=$(jstr "$json" model)
  started=$(started_of "$raw")
  marker=$(cat "${SESS_DIR}/${sid}.live" 2>/dev/null)

  local fields=(host "$HOST" project "$project" cwd "$cwd")
  case "$event" in
    SessionStart)
      # A turn already recorded means the prompt won the race: keep its
      # status. A resume is the session coming back, and always waits first.
      if [ -z "$marker" ] || [ "$marker" = start ] \
         || [ "$(jstr "$json" source)" = resume ]; then
        fields+=(status awaiting) ; printf 'start' > "${SESS_DIR}/${sid}.live" 2>/dev/null
      else
        return 0    # no status to add, and a status-less HSET on a key the
                    # turn's own write failed to create is a hash readers reject
      fi
      ;;
    UserPromptSubmit|Resumed)
      fields+=(status working) ; printf 'turn' > "${SESS_DIR}/${sid}.live" 2>/dev/null ;;
    PermissionRequest)
      # Remember WHICH command is waiting: the payload has no tool_use_id
      # (measured), and a parallel tool finishing must not read as the answer.
      fields+=(status blocked)
      printf 'blocked %s' "$(cmd_sum "$json")" > "${SESS_DIR}/${sid}.live" 2>/dev/null ;;
    Stop)
      fields+=(status awaiting) ; printf 'turn' > "${SESS_DIR}/${sid}.live" 2>/dev/null ;;
  esac
  fields+=(ts "$NOW")
  [ -n "$started" ] && fields+=(started_ts "$started")
  [ -n "$model" ] && fields+=(model "$model")
  cmd hset "$key" "${fields[@]}"
  cmd expire "$key" "$KDD_TTL_S"
  send
  lock_drop
  return 0
}

case "$1" in
  poll) poll_mode ;;
  hook) hook_mode ;;
esac
exit 0
