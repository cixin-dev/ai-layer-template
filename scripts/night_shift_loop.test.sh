#!/usr/bin/env bash
# Unit tests for the Night Shift outer loop (scripts/night_shift_loop.sh).
#
# All externals — gh, the executor ($RUN), sleep — are dependency-injected so
# every test runs offline with zero credit spend. Pattern mirrors
# scripts/night_shift_run.test.sh (assert helpers, TIMELINE ordering, fake bins).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOOP="$SCRIPT_DIR/night_shift_loop.sh"

WORK="$(mktemp -d /tmp/nightshiftlooptest.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0

assert_eq() {       # $1 got  $2 want  $3 desc
  if [ "$1" != "$2" ]; then
    echo "FAIL: $3 (want '$2' got '$1')"
    FAILURES=$((FAILURES + 1))
  fi
}

assert_contains() {     # $1 haystack  $2 needle  $3 desc
  if ! printf '%s' "$1" | grep -qF -- "$2"; then
    echo "FAIL: $3 (missing '$2')"
    FAILURES=$((FAILURES + 1))
  fi
}

assert_not_contains() { # $1 haystack  $2 needle  $3 desc
  if printf '%s' "$1" | grep -qF -- "$2"; then
    echo "FAIL: $3 (unexpected '$2')"
    FAILURES=$((FAILURES + 1))
  fi
}

# Every line starts with one local timestamp, e.g. `2026-12-31 12:40:03 +0800 dispatch: #62`.
assert_stamped() {      # $1 loop output  $2 desc
  local bad
  bad="$(printf '%s\n' "$1" | grep -vE '^[0-9]{4}(-[0-9]{2}){2} [0-9]{2}(:[0-9]{2}){2} [+-][0-9]{4} [a-z]')" || true
  if [ -z "$1" ] || [ -n "$bad" ]; then
    echo "FAIL: $2 (no timestamp on: '${bad:-no output at all}')"
    FAILURES=$((FAILURES + 1))
  fi
}

nlines() { wc -l < "$1" | tr -d ' '; }

# =============================================================================
# Fake bins
# =============================================================================

BIN="$WORK/bin"; mkdir -p "$BIN"

# --- fake gh -----------------------------------------------------------------
# FAKE_GH_TSV — the TSV rows gh issue list would emit (tab-separated number<TAB>csv-labels).
# FAKE_CLAIMED — space-separated set of issue numbers that are in-progress.
# All calls are logged to TIMELINE when set.
cat > "$BIN/gh" << 'GHEOF'
#!/usr/bin/env bash
[ -n "${TIMELINE:-}" ] && echo "gh $*" >> "$TIMELINE"
case "$1 $2" in
  "issue list")
    # FAKE_GH_FAIL — model an auth/network failure (non-zero, nothing on stdout)
    [ "${FAKE_GH_FAIL:-0}" = "1" ] && { echo "gh: fake failure" >&2; exit 4; }
    # emit FAKE_GH_TSV lines; add in-progress when pre-claimed or dynamically claimed
    while IFS=$'\t' read -r num labels; do
      [ -z "$num" ] && continue
      extra=""
      # static pre-claim list
      for claimed_n in ${FAKE_CLAIMED:-}; do
        if [ "$claimed_n" = "$num" ]; then extra=",in-progress"; fi
      done
      # dynamic claim written by fake run on failure
      if [ -n "${RUN_STATE:-}" ] && [ -f "${RUN_STATE}/claimed-$num" ]; then
        extra=",in-progress"
      fi
      printf '%s\t%s%s\n' "$num" "$labels" "$extra"
    done <<< "${FAKE_GH_TSV:-}"
    ;;
  "issue view")
    # `gh issue view <n> --json state --jq .state` → print the raw state string.
    # FAKE_CLOSED is a space-list of issue numbers to report CLOSED; all others OPEN.
    n="$3"; st="OPEN"
    for c in ${FAKE_CLOSED:-}; do [ "$c" = "$n" ] && st="CLOSED"; done
    printf '%s\n' "$st"
    ;;
esac
exit 0
GHEOF
chmod +x "$BIN/gh"

# --- fake RUN (executor) -----------------------------------------------------
# Responds to `snapshot <N>`: emits PR_OPEN and ESCALATED from marker files.
# On `run <N>` (or bare `<N>`): marks the issue terminal and logs to TIMELINE.
# FAKE_RUN_FAIL_N — if set, returns exit FAKE_RUN_RC (default 4) for that issue number.
# FAKE_SNAPSHOT_LAG — if set, `snapshot` writes its second line that many seconds late.
# FAKE_SPAWNER_BAD — if 1, `check-claude` refuses with rc 5.
cat > "$BIN/run" << 'RUNEOF'
#!/usr/bin/env bash
[ -n "${TIMELINE:-}" ] && echo "run $*" >> "$TIMELINE"
cmd="$1"
case "$cmd" in
  snapshot)
    n="$2"
    pr=0; esc=0
    [ -f "${RUN_STATE:-}/pr-open-$n"  ] && pr=1
    [ -f "${RUN_STATE:-}/escalated-$n" ] && esc=1
    printf 'PR_OPEN=%s\n' "$pr"
    [ -n "${FAKE_SNAPSHOT_LAG:-}" ] && sleep "$FAKE_SNAPSHOT_LAG"
    printf 'ESCALATED=%s\n' "$esc"
    ;;
  check-claude)
    [ "${FAKE_SPAWNER_BAD:-0}" = "1" ] && exit 5
    ;;
  *)
    # bare number or "run N"
    n="$cmd"
    if [ "${FAKE_RUN_FAIL_NOCLAIM_N:-}" = "$n" ]; then
      # failure WITHOUT claiming: models the claim write not sticking (gh … || true
      # swallowed the error) or the executor dying pre-claim. The Issue stays
      # ready-and-unclaimed, so select_issue keeps returning it (H1 hot-spin bait).
      exit 4
    fi
    if [ "${FAKE_RUN_LIMIT_N:-}" = "$n" ]; then   # usage limit: claim released, wait recorded
      echo $(( $(date +%s) + 600 )) > "$NIGHT_SHIFT_STATE_DIR/usage-limit"
      exit 8
    fi
    if [ "${FAKE_RUN_FAIL_N:-}" = "$n" ]; then
      # failure: write claimed marker (executor kept in-progress); no pr-open
      [ -n "${RUN_STATE:-}" ] && : > "${RUN_STATE}/claimed-$n"
      exit "${FAKE_RUN_RC:-4}"
    fi
    # success: mark terminal (pr-open); clear any claimed marker
    if [ -n "${RUN_STATE:-}" ]; then
      : > "${RUN_STATE}/pr-open-$n"
      rm -f "${RUN_STATE}/claimed-$n"
    fi
    ;;
esac
exit 0
RUNEOF
chmod +x "$BIN/run"

# --- fake SLEEP --------------------------------------------------------------
# Logs to TIMELINE. If SLEEP_CREATES_STOP is set, writes the stop file on first
# call (L4: mid-run kill switch test).
cat > "$BIN/fakesleep" << 'SLEEPEOF'
#!/usr/bin/env bash
[ -n "${TIMELINE:-}" ] && echo "sleep $*" >> "$TIMELINE"
if [ "${SLEEP_CREATES_STOP:-0}" = "1" ] && [ ! -f "${STOP_CREATED:-/dev/null}.done" ]; then
  touch "${STOP_FILE_PATH:-}"
  touch "${STOP_CREATED:-/dev/null}.done" 2>/dev/null || true
fi
exit 0
SLEEPEOF
chmod +x "$BIN/fakesleep"

# --- fake NOTIFY -------------------------------------------------------------
cat > "$BIN/notify" << 'NOTIFYEOF'
#!/usr/bin/env bash
[ -n "${NOTIFY_LOG:-}" ] && echo "notify $*" >> "$NOTIFY_LOG"
exit 0
NOTIFYEOF
chmod +x "$BIN/notify"

# Hermetic by default: every drain below would otherwise fetch + fast-forward the
# REAL checkout this suite runs in. Slice Y opts back in against a throwaway fixture.
export NIGHT_SHIFT_SYNC=0
export NIGHT_SHIFT_NOTIFY="$BIN/notify"

# =============================================================================
# Slice S — select_issue
# =============================================================================

# (S1) lowest-numbered ready Issue wins when multiple are ready.
ST1="$WORK/state-s1"; mkdir -p "$ST1"
RS1="$WORK/run-s1"; mkdir -p "$RS1"
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS1" NIGHT_SHIFT_STATE_DIR="$ST1" \
       FAKE_GH_TSV="$(printf '63\tready-for-agent\n62\tready-for-agent')" \
       bash "$LOOP" select 2>&1)"
assert_eq "$got" "62" "(S1) lowest-numbered ready issue wins"

# (S2) in-progress candidates are skipped.
ST2="$WORK/state-s2"; mkdir -p "$ST2"
RS2="$WORK/run-s2"; mkdir -p "$RS2"
# issue 62 is in-progress (via FAKE_CLAIMED), 63 is fresh
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS2" NIGHT_SHIFT_STATE_DIR="$ST2" \
       FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
       FAKE_CLAIMED="62" \
       bash "$LOOP" select 2>&1)"
assert_eq "$got" "63" "(S2) in-progress issue skipped"

# (S3a) PR_OPEN=1 → issue is terminal, excluded.
ST3a="$WORK/state-s3a"; mkdir -p "$ST3a"
RS3a="$WORK/run-s3a"; mkdir -p "$RS3a"
: > "$RS3a/pr-open-62"   # 62 is terminal (PR open)
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS3a" NIGHT_SHIFT_STATE_DIR="$ST3a" \
       FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
       bash "$LOOP" select 2>&1)"
assert_eq "$got" "63" "(S3a) PR_OPEN=1 issue excluded; next candidate selected"

# (S3b) ESCALATED=1 → issue is terminal, excluded.
ST3b="$WORK/state-s3b"; mkdir -p "$ST3b"
RS3b="$WORK/run-s3b"; mkdir -p "$RS3b"
: > "$RS3b/escalated-62"   # 62 is escalated
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS3b" NIGHT_SHIFT_STATE_DIR="$ST3b" \
       FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
       bash "$LOOP" select 2>&1)"
assert_eq "$got" "63" "(S3b) ESCALATED=1 issue excluded; next candidate selected"

# (S3c) the match does not depend on how fast `snapshot` writes: its second line comes after the
# matching one, late enough that a reader which quits at the match is gone (#139).
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS3a" NIGHT_SHIFT_STATE_DIR="$ST3a" FAKE_SNAPSHOT_LAG=0.5 \
       FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
       bash "$LOOP" select 2>&1)"
assert_eq "$got" "63" "(S3c) PR_OPEN=1 issue excluded when snapshot is still writing"

# (S4) empty ready set → empty output.
ST4="$WORK/state-s4"; mkdir -p "$ST4"
RS4="$WORK/run-s4"; mkdir -p "$RS4"
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS4" NIGHT_SHIFT_STATE_DIR="$ST4" \
       FAKE_GH_TSV="" \
       bash "$LOOP" select 2>&1)"
assert_eq "$got" "" "(S4) empty ready set → empty output"

# (S5) gh failure → says so; must not read as an empty queue (S4 is the known-good: silent).
RC=0
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS4" NIGHT_SHIFT_STATE_DIR="$ST4" FAKE_GH_FAIL=1 \
       bash "$LOOP" select 2>&1)" || RC=$?
assert_eq "$RC" "0" "(S5) gh failure → select still exits 0"
assert_contains "$got" "gh issue list failed (rc=4)" "(S5) gh failure is reported with its rc"
assert_stamped "$(grep '^gh: ' -v <<< "$got")" "(S5) gh failure is timestamped"

# =============================================================================
# Slice D — drain
# =============================================================================

# (D1) two ready Issues drained back-to-back; SLEEP never invoked.
TL_D1="$WORK/tl-d1"; : > "$TL_D1"
ST_D1="$WORK/state-d1"; mkdir -p "$ST_D1"
RS_D1="$WORK/run-d1"; mkdir -p "$RS_D1"
RC=0
OUT_D1="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_D1" NIGHT_SHIFT_STATE_DIR="$ST_D1" TIMELINE="$TL_D1" \
           FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
           bash "$LOOP" drain 2>&1)" || RC=$?
assert_eq "$RC" "0" "(D1) two-issue drain → exit 0"
assert_contains "$OUT_D1" "dispatch: #62" "(D1) issue 62 dispatched"
assert_contains "$OUT_D1" "dispatch: #63" "(D1) issue 63 dispatched"
assert_not_contains "$(cat "$TL_D1")" "sleep" "(D1) sleep never invoked while work exists"

# (D2) executor failure (rc 4) → drain returns 0, issue stays claimed, no re-dispatch.
# Issue 62 starts fresh (not claimed). Fake run fails with rc 4 and writes a claimed
# marker; fake gh reflects it on the next select call → queue appears empty → drain exits.
TL_D2="$WORK/tl-d2"; : > "$TL_D2"
ST_D2="$WORK/state-d2"; mkdir -p "$ST_D2"
RS_D2="$WORK/run-d2"; mkdir -p "$RS_D2"
RC=0
OUT_D2="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_D2" NIGHT_SHIFT_STATE_DIR="$ST_D2" TIMELINE="$TL_D2" \
           FAKE_GH_TSV="$(printf '62\tready-for-agent')" \
           FAKE_RUN_FAIL_N="62" \
           bash "$LOOP" drain 2>&1)" || RC=$?
assert_eq "$RC" "0" "(D2) executor failure → drain still exits 0"
assert_contains "$OUT_D2" "executor rc=4" "(D2) failure message logged to stderr"
# dispatched exactly once; claimed marker written; no re-dispatch on next pass
dispatch_count="$(grep -c '^run 62$' "$TL_D2" || echo 0)"
assert_eq "$dispatch_count" "1" "(D2) issue dispatched exactly once"
assert_not_contains "$(cat "$TL_D2")" "sleep" "(D2) sleep never invoked in drain"

# (D3) executor fails WITHOUT claiming (claim didn't stick) → drain must NOT hot-spin.
# Issue 62 stays ready-and-unclaimed forever, so a naive drain would re-select and
# re-dispatch it unbounded (the H1 finding). The no-progress guard must end the pass
# after one dispatch. Hard `timeout` turns a regression (infinite loop) into a red
# assertion instead of a hung suite.
TL_D3="$WORK/tl-d3"; : > "$TL_D3"
ST_D3="$WORK/state-d3"; mkdir -p "$ST_D3"
RS_D3="$WORK/run-d3"; mkdir -p "$RS_D3"
RC=0
OUT_D3="$(timeout 20 env NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_D3" NIGHT_SHIFT_STATE_DIR="$ST_D3" TIMELINE="$TL_D3" \
           FAKE_GH_TSV="$(printf '62\tready-for-agent')" \
           FAKE_RUN_FAIL_NOCLAIM_N="62" \
           bash "$LOOP" drain 2>&1)" || RC=$?
assert_eq "$RC" "0" "(D3) claim-not-stuck failure → drain exits 0, no hot-spin (timeout=fail)"
assert_contains "$OUT_D3" "no progress on #62" "(D3) no-progress guard message printed"
assert_stamped "$OUT_D3" "(D3) every log line is timestamped"
dispatch_count_d3="$(grep -c '^run 62$' "$TL_D3" || echo 0)"
assert_eq "$dispatch_count_d3" "1" "(D3) issue dispatched exactly once, not re-dispatched"

# (D4) stuck low Issue must NOT starve a higher ready Issue (#84 head-of-line fix).
# Issue 62 fails-to-claim (stays ready-and-unclaimed → re-selectable forever); 63 is
# ready and succeeds. Skip-and-continue must drain BOTH in one pass: 62 exactly once
# (excluded after its first dispatch → H1 hot-spin bound preserved) and 63 reached —
# a naive drain that ends the pass on 62's no-progress drops 63 (run63 == 0). Hard
# `timeout` turns a head-of-line-blocking regression (loop or drop) into a red
# assertion instead of a hung suite.
TL_D4="$WORK/tl-d4"; : > "$TL_D4"
ST_D4="$WORK/state-d4"; mkdir -p "$ST_D4"
RS_D4="$WORK/run-d4"; mkdir -p "$RS_D4"
RC=0
OUT_D4="$(timeout 20 env NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_D4" NIGHT_SHIFT_STATE_DIR="$ST_D4" TIMELINE="$TL_D4" \
           FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
           FAKE_RUN_FAIL_NOCLAIM_N="62" \
           bash "$LOOP" drain 2>&1)" || RC=$?
assert_eq "$RC" "0" "(D4) stuck-low + ready-high → drain exits 0, no hot-spin (timeout=fail)"
assert_contains "$OUT_D4" "dispatch: #62" "(D4) stuck low issue 62 dispatched"
assert_contains "$OUT_D4" "dispatch: #63" "(D4) higher ready issue 63 reached (head-of-line fix)"
run62_d4="$(grep -c '^run 62$' "$TL_D4" || echo 0)"
assert_eq "$run62_d4" "1" "(D4) stuck issue 62 dispatched exactly once (H1 bound preserved)"
run63_d4="$(grep -c '^run 63$' "$TL_D4" || echo 0)"
assert_eq "$run63_d4" "1" "(D4) higher issue 63 dispatched once (would be 0 pre-fix — starved)"

# drain_case NAME [VAR=val…] — one drain over ready 62 + 63; sets RC, OUT, TL, NL.
drain_case() {
  local name="$1"; shift
  TL="$WORK/tl-$name"; NL="$WORK/notify-$name"
  mkdir -p "$WORK/state-$name" "$WORK/run-$name"; : > "$TL"; : > "$NL"
  RC=0
  OUT="$(env NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
             NIGHT_SHIFT_SLEEP="$BIN/fakesleep" NOTIFY_LOG="$NL" \
             RUN_STATE="$WORK/run-$name" NIGHT_SHIFT_STATE_DIR="$WORK/state-$name" TIMELINE="$TL" \
             FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" "$@" \
             timeout 20 bash "$LOOP" drain 2>&1)" || RC=$?
  assert_stamped "$OUT" "($name) every log line is timestamped"
}

# (D5) rc 3 → recorded as capped, one push, and the queue goes on.
drain_case d5 FAKE_RUN_FAIL_N=62 FAKE_RUN_RC=3
assert_eq "$RC" "0" "(D5) capped run → drain exits 0"
assert_contains "$OUT" "finished: #62 — capped, executor rc=3" "(D5) capped is its own outcome"
assert_contains "$(cat "$NL")" "Night Shift task stuck #62: capped" "(D5) stuck Issue is pushed"
assert_eq "$(wc -l < "$NL" | tr -d ' ')" "1" "(D5) exactly one push"
assert_contains "$(cat "$TL")" "run 63" "(D5) a capped Issue does not end the pass"

# (D6) session-level failure (rc 1) → one push, pass ends, 63 is not claimed.
drain_case d6 FAKE_RUN_FAIL_N=62 FAKE_RUN_RC=1
assert_eq "$RC" "0" "(D6) session failure → drain exits 0"
assert_contains "$OUT" "is not a verdict on #62" "(D6) reason for ending the pass is logged"
assert_eq "$(wc -l < "$NL" | tr -d ' ')" "1" "(D6) exactly one push"
assert_not_contains "$(cat "$TL")" "run 63" "(D6) next Issue left unclaimed"

# (D6b) blocked session (rc 7) → its own outcome in the push; the pass ends like any session failure,
# because what blocks one session (a dirty main) would block the next Issue's too.
drain_case d6b FAKE_RUN_FAIL_N=62 FAKE_RUN_RC=7
assert_eq "$RC" "0" "(D6b) blocked → drain exits 0"
assert_contains "$(cat "$NL")" "Night Shift task stuck #62: blocked" "(D6b) pushed as blocked"
assert_not_contains "$(cat "$TL")" "run 63" "(D6b) next Issue left unclaimed"

# (D7) failure whose claim never stuck → no push (it would repeat every poll), queue goes on.
drain_case d7 FAKE_RUN_FAIL_NOCLAIM_N=62
assert_eq "$(cat "$NL")" "" "(D7) unclaimed failure is not pushed"
assert_contains "$(cat "$TL")" "run 63" "(D7) unclaimed failure does not end the pass (#84)"

# (D8) bad spawner → nothing dispatched, one push per streak; recovery clears the marker.
drain_case d8 FAKE_SPAWNER_BAD=1
assert_eq "$RC" "0" "(D8) bad spawner → drain exits 0"
assert_contains "$OUT" "spawner: REFUSED" "(D8) refusal is loud"
assert_not_contains "$OUT" "dispatch:" "(D8) nothing dispatched, so nothing claimed"
assert_contains "$(cat "$NL")" "Night Shift spawner refused" "(D8) first refusal is pushed"
drain_case d8 FAKE_SPAWNER_BAD=1
assert_eq "$(cat "$NL")" "" "(D8) second refused pass stays quiet"
drain_case d8
assert_contains "$OUT" "dispatch: #62" "(D8) recovered pass dispatches"
[ -f "$WORK/state-d8/spawner-refused" ] && d8_m=present || d8_m=gone
assert_eq "$d8_m" "gone" "(D8) recovery clears the refusal marker"

# (D9) usage limit (rc 8) → the pass ends, and no pass starts a session until the wait is over.
drain_case d9 FAKE_RUN_LIMIT_N=62
assert_eq "$RC" "0" "(D9) usage limit → drain exits 0"
assert_contains "$OUT" "finished: #62 — usage limit, executor rc=8" "(D9) its own outcome"
assert_not_contains "$(cat "$TL")" "run 63" "(D9) next Issue not started against the same limit"
assert_eq "$(cat "$NL")" "" "(D9) the loop adds no push of its own"
drain_case d9
assert_contains "$OUT" "usage limit: no session before" "(D9) a waiting pass says so"
assert_not_contains "$(cat "$TL")" "run " "(D9) a waiting pass runs nothing"
echo 1 > "$WORK/state-d9/usage-limit"   # the wait is over
drain_case d9
assert_contains "$OUT" "dispatch: #62" "(D9) the Issue is picked up again, no label edited"
# an empty queue ends the streak, so a limit next week is pushed again
echo 1 > "$WORK/state-d9/usage-limit"
echo phase=plan > "$WORK/state-d9/99.state"   # its GC line gives an otherwise silent pass some output
drain_case d9 FAKE_GH_TSV= FAKE_CLOSED=99
[ -e "$WORK/state-d9/usage-limit" ] && d9_m=present || d9_m=gone
assert_eq "$d9_m" "gone" "(D9) nothing left to retry → the old limit is forgotten"

# (D9b) usage limit whose release did not stick → still reported as stuck.
drain_case d9b FAKE_RUN_FAIL_N=62 FAKE_RUN_RC=8
assert_contains "$(cat "$NL")" "Night Shift task stuck #62: usage limit" "(D9b) a claim left behind is pushed"
assert_not_contains "$(cat "$TL")" "run 63" "(D9b) next Issue left unclaimed"

# =============================================================================
# Slice G — poll-time GC of closed-Issue loop state (drain sweep, #97)
# =============================================================================

# (G1) drain GC-sweeps CLOSED-Issue state and spares OPEN ones. 84 is CLOSED →
# its .state is cleared; 86 (escalated-but-open) and 87 (pr-open-but-open) keep
# their Issue OPEN → their .state survives. Empty queue (FAKE_GH_TSV="") so the
# drain does nothing but the sweep.
ST_G1="$WORK/state-g1"; mkdir -p "$ST_G1"
RS_G1="$WORK/run-g1"; mkdir -p "$RS_G1"
printf 'phase=plan\n'                  > "$ST_G1/84.state"
printf 'phase=validate\nescalated=1\n' > "$ST_G1/86.state"
printf 'phase=plan\n'                  > "$ST_G1/87.state"
RC=0
OUT_G1="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_G1" NIGHT_SHIFT_STATE_DIR="$ST_G1" \
           FAKE_GH_TSV="" FAKE_CLOSED="84" \
           bash "$LOOP" drain 2>&1)" || RC=$?
assert_eq "$RC" "0" "(G1) drain with GC sweep → exit 0"
assert_stamped "$OUT_G1" "(G1) GC line is timestamped"
[ -e "$ST_G1/84.state" ] && g1_84=present || g1_84=gone
assert_eq "$g1_84" "gone" "(G1) CLOSED #84 state cleared"
[ -e "$ST_G1/86.state" ] && g1_86=present || g1_86=gone
assert_eq "$g1_86" "present" "(G1) escalated-but-open #86 state survives"
[ -e "$ST_G1/87.state" ] && g1_87=present || g1_87=gone
assert_eq "$g1_87" "present" "(G1) pr-open-but-open #87 state survives"
assert_contains "$OUT_G1" "gc: #84" "(G1) GC logged the clear of #84"

# (G2) stop-sentinel safety: the *.state glob never matches the `stop` kill switch.
# State dir holds only `stop` + 88.state (CLOSED). drain GC-sweeps BEFORE the
# kill-switch short-circuit → 88.state cleared, stop file untouched.
ST_G2="$WORK/state-g2"; mkdir -p "$ST_G2"
RS_G2="$WORK/run-g2"; mkdir -p "$RS_G2"
: > "$ST_G2/stop"
printf 'phase=plan\n' > "$ST_G2/88.state"
RC=0
OUT_G2="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_G2" NIGHT_SHIFT_STATE_DIR="$ST_G2" \
           FAKE_GH_TSV="" FAKE_CLOSED="88" \
           bash "$LOOP" drain 2>&1)" || RC=$?
assert_eq "$RC" "0" "(G2) drain with stop sentinel present → exit 0"
[ -e "$ST_G2/stop" ] && g2_stop=present || g2_stop=gone
assert_eq "$g2_stop" "present" "(G2) stop sentinel untouched by GC (*.state glob excludes it)"
[ -e "$ST_G2/88.state" ] && g2_88=present || g2_88=gone
assert_eq "$g2_88" "gone" "(G2) CLOSED #88 state cleared before kill-switch short-circuit"

# =============================================================================
# Slice Y — clone sync (retroactive: night-shift-clone-auto-pull)
# =============================================================================
# Real-git fixture mirroring production: a bare origin, a dev clone that lands
# "merges", and the Night Shift clone `ns` running its OWN copy of the loop (as the
# cron wrapper does), so a pulled loop change is observable in the same pass.
# Origin advances by fetching into the bare repo.

mk_fixture() {  # $1 dir → dev/, origin.git/, ns/ at one commit carrying the loop
  mkdir -p "$1/dev/scripts"
  git init -q -b main "$1/dev"
  cp "$LOOP" "$SCRIPT_DIR/loop_state.sh" "$1/dev/scripts/"
  git -C "$1/dev" add -A
  git -C "$1/dev" -c user.email=t@t -c user.name=t commit -qm base
  git clone -q --bare "$1/dev" "$1/origin.git"
  git clone -q "$1/origin.git" "$1/ns"
}

land() {  # $1 dir → commit dev's pending edits (plus a marker) and advance origin/main
  date +%s%N > "$1/dev/landed"
  git -C "$1/dev" add -A
  git -C "$1/dev" -c user.email=t@t -c user.name=t commit -qm landed
  git -C "$1/origin.git" fetch -q "$1/dev" main:main
}

ns_drain() {  # $1 dir → one drain pass of the clone's own loop, sync on (output on stdout)
  timeout 20 env NIGHT_SHIFT_SYNC=1 NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
    NIGHT_SHIFT_SLEEP="$BIN/fakesleep" NIGHT_SHIFT_STATE_DIR="$1/state" \
    RUN_STATE="$1/run" NOTIFY_LOG="$1/notify.log" \
    FAKE_GH_TSV="$(printf '62\tready-for-agent')" \
    bash "$1/ns/scripts/night_shift_loop.sh" drain 2>&1
}

head_of() { git -C "$1" rev-parse "${2:-HEAD}"; }

# (Y1) idle-proof: the clone is behind origin by a landed change to the loop itself →
# drain fast-forwards main AND finishes the pass on the pulled code (re-exec), then
# dispatches. Pre-fix the clone never moved (sat two months stale at 6a8cc5c).
FX1="$WORK/fx-y1"; mk_fixture "$FX1"; mkdir -p "$FX1/run"
sed -i '/^drain() {$/a\  echo "NEWCODE: pass ran the pulled loop"' "$FX1/dev/scripts/night_shift_loop.sh"
land "$FX1"
RC=0; OUT_Y1="$(ns_drain "$FX1")" || RC=$?
assert_eq "$RC" "0" "(Y1) behind clone → drain exits 0"
assert_eq "$(head_of "$FX1/ns")" "$(head_of "$FX1/origin.git" main)" "(Y1) clone main fast-forwarded to origin/main"
assert_contains "$OUT_Y1" "sync: main" "(Y1) advance logged"
assert_stamped "$(grep -v '^NEWCODE' <<< "$OUT_Y1")" "(Y1) every log line is timestamped once across the re-exec"
assert_contains "$OUT_Y1" "NEWCODE: pass ran the pulled loop" "(Y1) rest of the pass re-exec'd onto the pulled loop"
assert_contains "$OUT_Y1" "dispatch: #62" "(Y1) pass still dispatches after the sync"

# (Y2) already current → silent (no sync line, no notify), dispatch proceeds.
FX2="$WORK/fx-y2"; mk_fixture "$FX2"; mkdir -p "$FX2/run"
RC=0; OUT_Y2="$(ns_drain "$FX2")" || RC=$?
assert_eq "$RC" "0" "(Y2) current clone → drain exits 0"
assert_not_contains "$OUT_Y2" "sync:" "(Y2) no sync output when already current"
assert_contains "$OUT_Y2" "dispatch: #62" "(Y2) dispatch proceeds"
[ -e "$FX2/notify.log" ] && y2_n=fired || y2_n=silent
assert_eq "$y2_n" "silent" "(Y2) no notify when current"

# (Y3) refused — clone left off main → HEAD untouched, loud, NO dispatch, notify once
# per refusal streak (a second refused pass stays quiet); back on main → the sync
# recovers, clears the streak marker, and the pass dispatches.
FX3="$WORK/fx-y3"; mk_fixture "$FX3"; mkdir -p "$FX3/run"
land "$FX3"
git -C "$FX3/ns" checkout -q -b stray
before_y3="$(head_of "$FX3/ns")"
RC=0; OUT_Y3="$(ns_drain "$FX3")" || RC=$?
assert_eq "$RC" "0" "(Y3) off-main clone → drain exits 0"
assert_eq "$(head_of "$FX3/ns")" "$before_y3" "(Y3) refused sync leaves HEAD untouched"
assert_contains "$OUT_Y3" "sync: REFUSED" "(Y3) refusal is loud"
assert_stamped "$OUT_Y3" "(Y3) refusal is timestamped"
assert_contains "$OUT_Y3" "'stray', not main" "(Y3) refusal names the off-main branch"
assert_not_contains "$OUT_Y3" "dispatch:" "(Y3) no dispatch on a clone that cannot sync"
RC=0; ns_drain "$FX3" > /dev/null || RC=$?
assert_eq "$(grep -c '^notify fail' "$FX3/notify.log" || echo 0)" "1" "(Y3) notify fires once per refusal streak"
git -C "$FX3/ns" checkout -q main
RC=0; OUT_Y3b="$(ns_drain "$FX3")" || RC=$?
assert_eq "$(head_of "$FX3/ns")" "$(head_of "$FX3/origin.git" main)" "(Y3) back on main → sync recovers"
[ -e "$FX3/state/sync-refused" ] && y3_m=present || y3_m=gone
assert_eq "$y3_m" "gone" "(Y3) recovery clears the refusal marker"
assert_contains "$OUT_Y3b" "dispatch: #62" "(Y3) recovered pass dispatches"

# (Y4) refused — clone main diverged from origin (a local commit) → never merged or
# reset: HEAD and the local commit stay, no dispatch.
FX4="$WORK/fx-y4"; mk_fixture "$FX4"; mkdir -p "$FX4/run"
land "$FX4"
: > "$FX4/ns/local-only"; git -C "$FX4/ns" add local-only
git -C "$FX4/ns" -c user.email=t@t -c user.name=t commit -qm local-only
before_y4="$(head_of "$FX4/ns")"
RC=0; OUT_Y4="$(ns_drain "$FX4")" || RC=$?
assert_eq "$RC" "0" "(Y4) diverged clone → drain exits 0"
assert_eq "$(head_of "$FX4/ns")" "$before_y4" "(Y4) diverged main neither merged nor reset"
assert_contains "$OUT_Y4" "sync: REFUSED" "(Y4) divergence is loud"
assert_not_contains "$OUT_Y4" "dispatch:" "(Y4) no dispatch on a diverged clone"

# (Y5) kill switch present → the sync never runs: a quiesced clone is the operator's.
FX5="$WORK/fx-y5"; mk_fixture "$FX5"; mkdir -p "$FX5/run" "$FX5/state"
land "$FX5"; : > "$FX5/state/stop"
before_y5="$(head_of "$FX5/ns")"
RC=0; ns_drain "$FX5" > /dev/null || RC=$?
assert_eq "$(head_of "$FX5/ns")" "$before_y5" "(Y5) stopped drain leaves the clone untouched"

# (Y6) NIGHT_SHIFT_SYNC=0 really skips — the hatch that keeps every other slice off the
# real checkout must itself be proven, or a broken hatch fast-forwards it silently.
FX6="$WORK/fx-y6"; mk_fixture "$FX6"; mkdir -p "$FX6/run"
land "$FX6"
before_y6="$(head_of "$FX6/ns")"
RC=0
OUT_Y6="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" NIGHT_SHIFT_STATE_DIR="$FX6/state" \
           RUN_STATE="$FX6/run" FAKE_GH_TSV="" \
           bash "$FX6/ns/scripts/night_shift_loop.sh" drain 2>&1)" || RC=$?
assert_eq "$(head_of "$FX6/ns")" "$before_y6" "(Y6) NIGHT_SHIFT_SYNC=0 leaves a behind clone untouched"
assert_not_contains "$OUT_Y6" "sync:" "(Y6) no sync output with the hatch off"

# (Y7) "dirty" is refused only where ff-only refuses: a local edit the pull would
# overwrite → refused, edit intact, no dispatch; an edit the pull doesn't touch rides
# along (fast-forwarded, dispatched); a failing fetch → refused.
FX7="$WORK/fx-y7"; mk_fixture "$FX7"; mkdir -p "$FX7/run"
echo "# landed" >> "$FX7/dev/scripts/loop_state.sh"; land "$FX7"
echo "# local" >> "$FX7/ns/scripts/loop_state.sh"
before_y7="$(head_of "$FX7/ns")"
RC=0; OUT_Y7="$(ns_drain "$FX7")" || RC=$?
assert_eq "$(head_of "$FX7/ns")" "$before_y7" "(Y7) edit the pull would overwrite → HEAD untouched"
assert_contains "$OUT_Y7" "sync: REFUSED" "(Y7) overwrite refusal is loud"
assert_not_contains "$OUT_Y7" "dispatch:" "(Y7) no dispatch when the pull would overwrite an edit"
assert_eq "$(tail -n 1 "$FX7/ns/scripts/loop_state.sh")" "# local" "(Y7) refused sync keeps the local edit"
FX7b="$WORK/fx-y7b"; mk_fixture "$FX7b"; mkdir -p "$FX7b/run"
land "$FX7b"
echo "# local" >> "$FX7b/ns/scripts/loop_state.sh"
RC=0; OUT_Y7b="$(ns_drain "$FX7b")" || RC=$?
assert_eq "$(head_of "$FX7b/ns")" "$(head_of "$FX7b/origin.git" main)" "(Y7) untouched edit → clone still fast-forwarded"
assert_eq "$(tail -n 1 "$FX7b/ns/scripts/loop_state.sh")" "# local" "(Y7) untouched edit carried across the pull"
assert_contains "$OUT_Y7b" "dispatch: #62" "(Y7) untouched edit → pass dispatches"
FX7c="$WORK/fx-y7c"; mk_fixture "$FX7c"; mkdir -p "$FX7c/run"
git -C "$FX7c/ns" remote set-url origin "$FX7c/missing.git"
RC=0; OUT_Y7c="$(ns_drain "$FX7c")" || RC=$?
assert_contains "$OUT_Y7c" "sync: REFUSED" "(Y7) failing fetch is refused"
assert_not_contains "$OUT_Y7c" "dispatch:" "(Y7) no dispatch when fetch fails"

# =============================================================================
# Slice L — loop (persistent poll + kill switch)
# =============================================================================

# (L1) empty queue → loop polls (sleep invoked) then exits after MAX_POLLS.
TL_L1="$WORK/tl-l1"; : > "$TL_L1"
ST_L1="$WORK/state-l1"; mkdir -p "$ST_L1"
RS_L1="$WORK/run-l1"; mkdir -p "$RS_L1"
RC=0
OUT_L1="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_L1" NIGHT_SHIFT_STATE_DIR="$ST_L1" TIMELINE="$TL_L1" \
           FAKE_GH_TSV="" \
           NIGHT_SHIFT_MAX_POLLS=2 \
           bash "$LOOP" loop 2>&1)" || RC=$?
assert_eq "$RC" "0" "(L1) empty queue loop exits 0 after MAX_POLLS"
assert_contains "$OUT_L1" "reached MAX_POLLS=2" "(L1) max polls message"
assert_stamped "$OUT_L1" "(L1) every log line is timestamped"
assert_contains "$(cat "$TL_L1")" "sleep" "(L1) sleep invoked when queue empty"

# (L2) happy-path ordering: dispatch logged BEFORE any sleep.
TL_L2="$WORK/tl-l2"; : > "$TL_L2"
ST_L2="$WORK/state-l2"; mkdir -p "$ST_L2"
RS_L2="$WORK/run-l2"; mkdir -p "$RS_L2"
RC=0
OUT_L2="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_L2" NIGHT_SHIFT_STATE_DIR="$ST_L2" TIMELINE="$TL_L2" \
           FAKE_GH_TSV="$(printf '62\tready-for-agent')" \
           NIGHT_SHIFT_MAX_POLLS=2 \
           bash "$LOOP" loop 2>&1)" || RC=$?
assert_eq "$RC" "0" "(L2) happy-path loop exits 0"
dispatch_ln="$(grep -n 'run 62' "$TL_L2" | head -1 | cut -d: -f1)"
sleep_ln="$(grep -n 'sleep' "$TL_L2" | head -1 | cut -d: -f1 || echo 9999)"
[ "${dispatch_ln:-0}" -lt "${sleep_ln:-9999}" ] && order_ok=yes || order_ok=no
assert_eq "$order_ok" "yes" "(L2) dispatch logged before any sleep (no fixed idle wait)"

# (L3) pre-existing STOP_FILE → exits immediately, no dispatch.
STOP_L3="$WORK/state-l3/stop"
mkdir -p "$WORK/state-l3"
touch "$STOP_L3"
TL_L3="$WORK/tl-l3"; : > "$TL_L3"
RS_L3="$WORK/run-l3"; mkdir -p "$RS_L3"
RC=0
OUT_L3="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           NIGHT_SHIFT_STOP_FILE="$STOP_L3" \
           RUN_STATE="$RS_L3" NIGHT_SHIFT_STATE_DIR="$WORK/state-l3" TIMELINE="$TL_L3" \
           FAKE_GH_TSV="$(printf '62\tready-for-agent')" \
           bash "$LOOP" loop 2>&1)" || RC=$?
assert_eq "$RC" "0" "(L3) pre-existing stop file → exit 0"
assert_contains "$OUT_L3" "kill switch" "(L3) kill switch message printed"
assert_stamped "$OUT_L3" "(L3) kill switch line is timestamped"
assert_not_contains "$(cat "$TL_L3")" "run 62" "(L3) no dispatch when stop file present"

# (L4) kill switch mid-run: fake sleep writes stop file on first call.
STOP_L4_DIR="$WORK/state-l4"; mkdir -p "$STOP_L4_DIR"
STOP_L4="$STOP_L4_DIR/stop"
TL_L4="$WORK/tl-l4"; : > "$TL_L4"
RS_L4="$WORK/run-l4"; mkdir -p "$RS_L4"
# issue 62 gets drained in first poll; second poll starts, sleep fires, writes stop, loop stops
cat > "$BIN/fakesleep-l4" << SLEEP4EOF
#!/usr/bin/env bash
[ -n "\${TIMELINE:-}" ] && echo "sleep \$*" >> "\$TIMELINE"
touch "$STOP_L4"
exit 0
SLEEP4EOF
chmod +x "$BIN/fakesleep-l4"
RC=0
OUT_L4="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep-l4" \
           NIGHT_SHIFT_STOP_FILE="$STOP_L4" \
           RUN_STATE="$RS_L4" NIGHT_SHIFT_STATE_DIR="$STOP_L4_DIR" TIMELINE="$TL_L4" \
           FAKE_GH_TSV="$(printf '62\tready-for-agent')" \
           NIGHT_SHIFT_MAX_POLLS=5 \
           bash "$LOOP" loop 2>&1)" || RC=$?
assert_eq "$RC" "0" "(L4) mid-run kill switch → exit 0"
assert_contains "$OUT_L4" "kill switch" "(L4) kill switch message after sleep-triggered stop"
# sleep invoked exactly once (second poll stopped by kill switch check)
sleep_count="$(grep -c 'sleep' "$TL_L4" || echo 0)"
assert_eq "$sleep_count" "1" "(L4) sleep invoked exactly once before kill switch detected"

# (L5) CONCURRENCY != 1 → non-zero exit + "serial only" message.
RC=0
OUT_L5="$(NIGHT_SHIFT_CONCURRENCY=2 bash "$LOOP" loop 2>&1)" || RC=$?
[ "$RC" -ne 0 ] && concur_ok=yes || concur_ok=no
assert_eq "$concur_ok" "yes" "(L5) concurrency != 1 exits non-zero"
assert_contains "$OUT_L5" "serial only" "(L5) serial-only error message"

# =============================================================================
# Slice E — entry dispatch (usage vs the credit-spending loop)
# =============================================================================

# (E1) -h/--help print usage and must NOT enter loop(). A regression maps them
# back to loop(); with no MAX_POLLS that loops forever, so `timeout` guards it.
for flag in -h --help; do
  RC=0
  OUT_E="$(timeout 20 bash "$LOOP" "$flag" 2>&1)" || RC=$?
  assert_eq "$RC" "0" "(E1) $flag exits 0"
  assert_contains "$OUT_E" "usage:" "(E1) $flag prints usage"
  assert_not_contains "$OUT_E" "idle: sleeping" "(E1) $flag does not enter loop"
done

# (E2) bare invocation is the documented primary entry → still runs loop().
ST_E2="$WORK/state-e2"; mkdir -p "$ST_E2"
RS_E2="$WORK/run-e2"; mkdir -p "$RS_E2"
RC=0
OUT_E2="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
           NIGHT_SHIFT_SLEEP="$BIN/fakesleep" \
           RUN_STATE="$RS_E2" NIGHT_SHIFT_STATE_DIR="$ST_E2" \
           FAKE_GH_TSV="" NIGHT_SHIFT_MAX_POLLS=1 \
           bash "$LOOP" 2>&1)" || RC=$?
assert_eq "$RC" "0" "(E2) bare invocation exits 0"
assert_contains "$OUT_E2" "reached MAX_POLLS=1" "(E2) bare invocation still enters loop"

# =============================================================================
# Summary
# =============================================================================

if [ "$FAILURES" -eq 0 ]; then
  echo "All tests passed."
else
  echo "$FAILURES test(s) FAILED."
  exit 1
fi
