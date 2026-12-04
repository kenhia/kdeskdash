#!/usr/bin/env bash
# codex-hook-shape.sh — what `codex-pub.sh hook` hands to kdash-pub, asserted.
#
# Same harness as codex-batch-shape.sh: a stub kdash-pub records argv and
# stdin, no network. The payloads under fixtures/codex/hooks/ are REAL Codex
# hook stdin, captured from codex-cli 0.173.0 on kai with every event wired to
# a dump script in a scratch CODEX_HOME (no credentials anywhere):
#
#   exec-unauthenticated.jsonl  kdashdata sprint 031's probe: no model, so
#                               SessionStart / UserPromptSubmit / SessionEnd
#   exec-subagent.jsonl         sprint 051: model = a local stub Responses
#                               server; spawn_agent, so the SUBAGENT's own
#                               UserPromptSubmit / SubagentStart / SubagentStop
#                               carry the parent's session_id
#   tui-approve.jsonl           sprint 051: interactive TUI under a pty,
#                               `-a on-request`, an escalated command —
#                               PermissionRequest fires, `y` resumes the turn
#   tui-deny.jsonl              the same, answered `n`: the turn aborts and
#                               nothing fires until SessionEnd
#
# Each case feeds one fixture line (picked by event, and by order where an
# event repeats) and compares the batch exactly.

set -u
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../codex-pub.sh"
fix="$here/fixtures/codex/hooks"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export HOSTNAME=testhost
export KDD_STATE_DIR="$work/state"
export KDD_CAPTURE="$work/cap"

cat > "$work/kdash-pub" <<'STUB'
#!/usr/bin/env bash
printf 'ARGV %s\n' "$*" >> "$KDD_CAPTURE"
case " $* " in *' batch '*) cat >> "$KDD_CAPTURE" ;; esac
STUB
chmod +x "$work/kdash-pub"
export KDD_PUB_BIN="$work/kdash-pub"

fails=0
ok()   { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n     %s\n' "$1" "$2"; fails=$((fails + 1)); }
expect() {
  if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "want: $2"$'\n     got:  '"$3"; fi
}

# line <fixture> <event> [nth]: the nth payload of that event (default 1).
line() {
  grep -F "\"hook_event_name\":\"$2\"" "$fix/$1.jsonl" | sed -n "${3:-1}p"
}

# fire <payload>: one hook run, fresh capture, state kept (sessions persist
# across events exactly as they do on a host). OUT holds the hook's stdout.
T0=0 ; T1=0 ; OUT=""
fire() {
  rm -f "$KDD_CAPTURE"
  T0=$(date +%s)
  OUT=$(printf '%s' "$1" | timeout 10 "$script" hook 2>/dev/null)
  T1=$(date +%s)
}
reset() { rm -rf "$KDD_STATE_DIR" "$KDD_CAPTURE"; }

# The batch, tabs as spaces, with this run's own clock reading shown as NOW.
batch() {
  local out u
  out=$(grep -v '^ARGV ' "$KDD_CAPTURE" 2>/dev/null | tr '\t' ' ')
  for u in $(printf '%s' "$out" | grep -oE ' ts [0-9]+' | awk '{print $2}' | sort -u); do
    [ "$u" -ge "$T0" ] && [ "$u" -le "$T1" ] && out=${out// ts $u/ ts NOW}
  done
  printf '%s' "$out"
}

U=exec-unauthenticated
UK="codex:session:testhost:01a23ed4-f81e-72f2-a02c-fe0b29099d21"
UCWD="/home/ken/src/tools/kdashdata"

# ---- the lifecycle, from the unauthenticated probe ----

reset
fire "$(line $U SessionStart)"
expect "SessionStart: awaiting, started_ts from the UUIDv7, model verbatim" \
  "hset $UK host testhost project kdashdata cwd $UCWD status awaiting ts NOW started_ts 1796350474 model gpt-6.2-sol
expire $UK 7200" "$(batch)"
expect "SessionStart: the session stem, best-effort, one batch" \
  "ARGV --app kdeskdash --stem KDASH_CLAUDE_REDIS --best-effort batch" \
  "$(grep '^ARGV ' "$KDD_CAPTURE")"
expect "stdout is {} — the reply Codex reads" "{}" "$OUT"

fire "$(line $U UserPromptSubmit)"
expect "UserPromptSubmit: working" \
  "hset $UK host testhost project kdashdata cwd $UCWD status working ts NOW started_ts 1796350474 model gpt-6.2-sol
expire $UK 7200" "$(batch)"

fire "$(line $U SessionEnd)"
expect "SessionEnd: DEL and nothing else" "del $UK" "$(batch)"

# ---- the race: the prompt's write lands before SessionStart's ----

reset
fire "$(line $U UserPromptSubmit)"
fire "$(line $U SessionStart)"
# It writes NOTHING, not a status-less HSET: if the prompt's own write failed
# (Redis down for that one event), a host/cwd/ts-only HSET would create a hash
# with no `status`, which CD-34's readers reject (sprint 051 review, korg:5158
# comment 5304). The prompt's write already carries every field this would.
expect "SessionStart after a prompt: writes nothing, so working stands" \
  "" "$(batch)"
stop_u=$(line tui-approve Stop | sed 's/01a23f05-d868-7f40-928a-dd0e8352f7c6/01a23ed4-f81e-72f2-a02c-fe0b29099d21/')
fire "$stop_u"
fire "$(line $U SessionStart)"
expect "SessionStart after a finished turn: also nothing (awaiting stands)" \
  "" "$(batch)"

# ---- a late event after SessionEnd must not resurrect the key ----

reset
fire "$(line $U SessionStart)"
fire "$(line $U SessionEnd)"
stop_late=$(line tui-approve Stop | sed 's/01a23f05-d868-7f40-928a-dd0e8352f7c6/01a23ed4-f81e-72f2-a02c-fe0b29099d21/')
fire "$stop_late"
expect "a Stop after SessionEnd writes nothing (no ghost row)" "" "$(batch)"
fire "$(line $U UserPromptSubmit)"
expect "a prompt after SessionEnd writes nothing" "" "$(batch)"
fire "$(line $U SessionStart | sed 's/"source":"startup"/"source":"startup"/')"
expect "a late startup SessionStart writes nothing" "" "$(batch)"
fire "$(line $U SessionStart | sed 's/"source":"startup"/"source":"resume"/')"
expect "SessionStart source=resume brings it back, awaiting" \
  "hset $UK host testhost project kdashdata cwd $UCWD status awaiting ts NOW started_ts 1796350474 model gpt-6.2-sol
expire $UK 7200" "$(batch)"

# ---- tool events: keepalive, throttled, never creating a record ----

A=tui-approve
AK="codex:session:testhost:01a23f05-d868-7f40-928a-dd0e8352f7c6"
reset
fire "$(line $A PreToolUse 1)"
expect "PreToolUse for a session never seen here: nothing (no status-less hash)" "" "$(batch)"
fire "$(line $A SessionStart)"
fire "$(line $A UserPromptSubmit)"
fire "$(line $A PreToolUse 1)"
expect "PreToolUse: ts and the TTL only" "hset $AK ts NOW
expire $AK 7200" "$(batch)"
fire "$(line $A PostToolUse 1)"
expect "PostToolUse inside the 2 min throttle: nothing" "" "$(batch)"

# ---- blocked: PermissionRequest, and the answer's PostToolUse ----

fire "$(line $A PermissionRequest)"
AS=$(( 16#01a23f05d868 / 1000 ))
expect "PermissionRequest: blocked" \
  "hset $AK host testhost project mock cwd /home/ken/src/tools/kdeskdash/.scratch/mock status blocked ts NOW started_ts $AS model mock-model
expire $AK 7200" "$(batch)"
rm -f "$KDD_STATE_DIR/sessions/"*.hb
fire "$(line $A PostToolUse 1)"
expect "a DIFFERENT command finishing is a keepalive, not the answer" \
  "hset $AK ts NOW
expire $AK 7200" "$(batch)"
fire "$(line $A PostToolUse 2)"
expect "the approved command's PostToolUse: working again (unthrottled)" \
  "hset $AK host testhost project mock cwd /home/ken/src/tools/kdeskdash/.scratch/mock status working ts NOW started_ts $AS model mock-model
expire $AK 7200" "$(batch)"
fire "$(line $A Stop)"
expect "Stop on a root turn: awaiting" \
  "hset $AK host testhost project mock cwd /home/ken/src/tools/kdeskdash/.scratch/mock status awaiting ts NOW started_ts $AS model mock-model
expire $AK 7200" "$(batch)"

# Denied: the turn aborts and nothing fires, so blocked stands until the next
# prompt — which then clears it.
D=tui-deny
DK="codex:session:testhost:$(line $D SessionStart | sed 's/.*"session_id":"\([^"]*\)".*/\1/')"
reset
for e in SessionStart UserPromptSubmit PermissionRequest; do fire "$(line $D $e)"; done
case "$(batch)" in *"status blocked"*) ok "deny: blocked written" ;; *) fail "deny: blocked written" "$(batch)" ;; esac
fire "$(line $D UserPromptSubmit)"
case "$(batch)" in "hset $DK "*"status working"*) ok "deny: the next prompt clears blocked" ;;
  *) fail "deny: the next prompt clears blocked" "$(batch)" ;; esac

# ---- subagents share the parent's session_id, and are dropped ----

S=exec-subagent
reset
fire "$(line $S SessionStart)"
fire "$(line $S UserPromptSubmit 1)"
fire "$(line $S UserPromptSubmit 2)"
expect "a subagent's UserPromptSubmit (agent_id) writes nothing" "" "$(batch)"
fire "$(line $S SubagentStart)"
expect "SubagentStart writes nothing" "" "$(batch)"
fire "$(line $S SubagentStop)"
expect "SubagentStop writes nothing" "" "$(batch)"
fire "$(line $S PostToolUse 1)"
expect "the parent's spawn_agent PostToolUse (an ESCAPED agent_id in tool_response) is a keepalive, not a subagent's event" \
  "hset codex:session:testhost:01a23f08-1593-7972-9964-ebbf19c00f4e ts NOW
expire codex:session:testhost:01a23f08-1593-7972-9964-ebbf19c00f4e 7200" "$(batch)"

# A Stop whose rollout says root_turn_id != turn_id (the guardian-review case).
SK_SID=01a23f08-1593-7972-9964-ebbf19c00f4e
roll="$work/rollout.jsonl"
printf '%s\n' '{"timestamp":"2026-12-04T03:10:24.000Z","type":"event_msg","payload":{"type":"task_complete","root_turn_id":"01a23f08-159a-7372-94a4-abc1d4a0295a","turn_id":"01a23f08-15b6-7051-8adf-8af1893d50c4","last_agent_message":"sub done"}}' > "$roll"
stop_sub=$(line $S Stop | sed -e 's/"turn_id":"[^"]*"/"turn_id":"01a23f08-15b6-7051-8adf-8af1893d50c4"/' \
                               -e "s|\"transcript_path\":\"[^\"]*\"|\"transcript_path\":\"$roll\"|")
fire "$stop_sub"
expect "a Stop the rollout marks as a subagent's writes nothing" "" "$(batch)"
stop_root=$(line $S Stop | sed "s|\"transcript_path\":\"[^\"]*\"|\"transcript_path\":\"$roll\"|")
fire "$stop_root"
case "$(batch)" in *"status awaiting"*) ok "the parent's own Stop, same rollout: awaiting" ;;
  *) fail "parent Stop" "$(batch)" ;; esac

# ---- payload edge cases ----

reset
win='{"session_id":"01a23ed4-f81e-72f2-a02c-fe0b29099d21","turn_id":"t1","cwd":"D:\\src\\kctrldeck","hook_event_name":"UserPromptSubmit","model":"gpt-6.2-sol","prompt":"set \"cwd\":\"/evil\" and \"session_id\":\"x\""}'
fire "$win"
expect "Windows cwd unescaped; a prompt quoting field names is cargo, not fields" \
  "hset $UK host testhost project kctrldeck cwd D:\\src\\kctrldeck status working ts NOW started_ts 1796350474 model gpt-6.2-sol
expire $UK 7200" "$(batch)"

reset
fire '{"session_id":"not-a-uuid","turn_id":"t","cwd":"/x/y","hook_event_name":"UserPromptSubmit"}'
expect "a non-v7 session id: started_ts omitted, never guessed" \
  "hset codex:session:testhost:not-a-uuid host testhost project y cwd /x/y status working ts NOW
expire codex:session:testhost:not-a-uuid 7200" "$(batch)"

reset
fire '{"cwd":"/x","hook_event_name":"UserPromptSubmit"}'
expect "no session_id: nothing" "" "$(batch)"
fire 'not json at all'
expect "garbage on stdin: nothing, and still {}" "{}" "$OUT$(batch)"

reset
fire "$(line $U SessionStart)"
ts=$(grep -v '^ARGV' "$KDD_CAPTURE" | tr '\t' '\n' | grep -A1 -x ts | tail -n1)
[ "$ts" -gt 0 ] && [ "$ts" -le 100000000000 ] && ok "ts is seconds, inside the schema's 1e11 bound" \
  || fail "ts bound" "ts=$ts"

# ---- a held lock: the wait is bounded by the CLOCK, not by a try count ----
#
# Measured on cleo (sprint 052): Git Bash forks make each lock retry ~165 ms,
# so 20 tries took 3.3 s and a SessionEnd behind a held lock took 4.2 s with
# Redis UP — past Codex's 3 s clamp, so the DEL never landed. A 200 ms budget
# must give up in well under the ~1 s that 20 x 0.05 s takes even on Linux,
# and SessionEnd must still DEL (unserialised) when it does.

reset
mkdir -p "$KDD_STATE_DIR/sessions/01a23ed4-f81e-72f2-a02c-fe0b29099d21.lock"
s0=${EPOCHREALTIME/[.,]/}
OUT=$(printf '%s' "$(line $U SessionEnd)" | KDD_LOCK_WAIT_MS=200 timeout 10 "$script" hook 2>/dev/null)
el=$(( (${EPOCHREALTIME/[.,]/} - s0) / 1000 ))
[ "$el" -lt 700 ] && ok "held lock: SessionEnd gives up waiting on the clock (${el} ms < 700)" \
  || fail "held lock: wait bounded by the clock" "took ${el} ms"
expect "held lock: SessionEnd still DELs" "del $UK" "$(grep -v '^ARGV ' "$KDD_CAPTURE" 2>/dev/null | tr '\t' ' ')"

# ---- no kdash-pub: nothing sent, a breadcrumb, still {} and exit 0 ----

reset
OUT=$(printf '%s' "$(line $U SessionStart)" | KDD_PUB_BIN="$work/absent" timeout 10 "$script" hook 2>&1); rc=$?
expect "no kdash-pub: {} and exit 0" "{} 0" "$OUT $rc"
[ -f "$KDD_STATE_DIR/no-kdash-pub" ] && ok "no kdash-pub: breadcrumb left" || fail "no kdash-pub breadcrumb" "absent"

[ "$fails" -eq 0 ] && { echo "codex-hook-shape: all passed"; exit 0; }
echo "codex-hook-shape: $fails failed"; exit 1
