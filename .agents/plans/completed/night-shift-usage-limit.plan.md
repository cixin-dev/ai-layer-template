# Plan: Night Shift — a usage limit waits, and an interrupted retry costs no attempt

## Summary
Two fixes from Issue #137. **Count:** the executor counts a red gate each time it *reads* one, so a retry
that is interrupted gets counted again. The store now remembers that the recorded `/validate` has been
counted. **Usage limit:** the executor recognises it, exits with rc 8, drops the claim and writes the time
of the next try to `.night-shift/usage-limit`. The loop starts no session before that time. The operator
gets one push per limit. The complete change was built and tested in a throwaway clone of `main` @
`482b264`, and Appendix A is that diff.

## User Story
As a Night Shift operator I want the queue to wait out a usage limit and carry on by itself, so that a
limit costs neither a label edit nor an attempt, and I hear about it once.

## Metadata
| Field | Value |
|-------|-------|
| Type | BUG_FIX |
| Complexity | MEDIUM |
| Systems affected | Night Shift store, executor and loop, their tests, the loop runbook |
| Issue | #137 |

Branch: `feat/137-night-shift-usage-limit`.

## Decisions
1. **Count once per recorded phase, in the store.** `count-red` increments only if the recorded phase has
   not been counted; `set-phase` re-arms it. This covers every interrupted retry (limit, network, crash,
   rc 7), because none of them reaches `set-phase`. `snapshot` still says `GATE=red`, so the decider picks
   the same retry again and does not change.
2. **A re-plan that wrote no new plan still costs an attempt.** That relied on the double count
   (`night_shift_run.sh:268-272`), so it now calls `incr-attempts` itself. Without that line the task
   re-plans until the cap ((C-lost) fails, Appendix C).
3. **Wait a fixed 30 minutes (`NIGHT_SHIFT_LIMIT_WAIT`), not until the reset time.** The plain JSON result
   gives the reset time only as display text, and an individual spend limit gave none at all. A try that
   comes too early took 1 to 2 s and cost $0. The price: up to 30 min (plus one poll) lost after a reset,
   and each try adds and removes `in-progress`, two entries in the Issue's timeline. During a weekly limit
   that is about 96 entries a day. A longer wait trades one for the other.
4. **The executor writes the wait, the loop only reads it.** Only the executor sees the session's JSON. It
   also decides about the push: a limit is new if no wait is recorded, or if the session had spent
   something before it hit the limit. A session that ends any other way, except a blocked one, removes the
   file, and so does a pass that finds nothing to do.
5. **The claim is released inside `claude_run`, not in `run()`.** `dispatch … || rc=$?` in `run()` would
   switch off `set -e` inside `dispatch`, and a failed session would then be recorded as done.
6. **Two signals for a usage limit:** `api_error == "usage_limit_reached"`, or the message `You've hit your
   … limit`. The field is exact but not documented; the message is documented
   (<https://code.claude.com/docs/en/errors>). If both ever change, the limit is an ordinary failure again,
   as today: claimed, one push.
7. **Not used: `CLAUDE_CODE_RETRY_WATCHDOG`**, which makes the session itself wait for the reset. The drain
   would hold its lock for hours, out of reach of the kill switch and of the clone sync, with no push. Its
   usage-limit wait is documented for 2.1.348 and later; the floor is 2.1.83.

## Assumptions & Risks
Probed on 2026-12-31 and 2027-01-01 with `claude` 2.1.358 against a local fake API, with a dummy token and
its own config directory: no real login, no credit.

| Claim | VERIFIED / ASSUMED | Evidence or mitigation |
|-------|--------------------|------------------------|
| A usage limit gives rc 1 and `api_error: "usage_limit_reached"` | **VERIFIED** against the fake API | 5-hour, weekly, org spend and individual spend limits, and a 5-hour limit that hits after a tool call: 5 of 5 |
| Known-bad: other API errors do not have that field | **VERIFIED** | A 429 without the quota headers, a 529 and a 401: rc 1, no `api_error`. The 429 says `not your usage limit` |
| `total_cost_usd` tells a new limit from the same one | **VERIFIED** | Limit on the first request: 0. Limit after a tool call: 0.00021 |
| The real loop, executor and `claude` do it together | **VERIFIED** | Appendix B. Limit: rc 8, claim gone, 1 push, #63 not started. Next poll: no session. After the wait: 1 session, still 1 push. Temporary 429: rc 1, claimed, `task stuck` push, no wait |
| Today's code counts one red gate three times and escalates | **VERIFIED** | New (C8) on `482b264`: attempts 3, sessions `implement plan`, one escalation push |
| Every new guard is seen to fail | **VERIFIED** | Appendix C: 11 breaks, 11 red; the control passes |
| A limit from the real API looks like the fake one | **ASSUMED** | The fake sent the headers that 2.1.358 reads. July's real message, `You've hit your session limit · resets 12am`, matches the text rule. After the first real one, look for `executor rc=8` in the log |
| A limit that only a sub-agent hits | **ASSUMED**, not probed | The main session should hit it on its next request. If it ends without an error, the phase is recorded, as today |
| No task is in flight when this lands | **ASSUMED** | The clone had no `.state` file on 2026-12-31. A task that already counted its red gate would be counted once more |

**Known limits**
- A phase that needs more than a whole limit window starts again after every reset, for as long as the
  Issue is offered. Each time costs a window and gives one push.
- If a re-plan session wrote the new plan and was then cut off, the next one sees that file as the "old"
  plan. If it changes nothing, that counts as a failed attempt.
- If GitHub refuses the release of the claim, the Issue stays claimed and gets the ordinary `task stuck`
  push ((D9b)).

## Out of scope
- Falling back to another agent (the Issue says so), and #128.
- Waiting after other failures: they stay claimed and reported.
- **A flaky test that this change does not cause.** `night_shift_loop.test.sh` fails now and then at (S3a) to
  (S3b), `want '63' got '62'`. `_terminal_for` (`night_shift_loop.sh:68-70`) pipes `snapshot` into `grep -q`,
  which can quit before `snapshot` has finished writing; `pipefail` then turns the match into a miss.
  Unchanged `main` picked the finished Issue in 6 of 900 selections under load, and in 0 of 900 with
  `grep -qE '…' <<< "$("$RUN" snapshot "$1" 2>/dev/null)"`. It needs its own Issue. If only this assertion
  fails, run the suite again and say so in the report.

## Patterns to Follow

**A failed session stops `dispatch` before the phase is recorded, also through the pipe (`pipefail`)**
```bash
# SOURCE: scripts/night_shift_run.sh:288-289
      claude_run "$dir" "/validate ${pp}" "$n" | tee "$(bash "$STORE" verdict-file "$n")"
      bash "$STORE" set-phase "$n" validate
```

**One push per streak, kept by a marker file in the state dir**
```bash
# SOURCE: scripts/night_shift_loop.sh:176-181
_spawner_refused() {
  _log "spawner: REFUSED — no dispatch until 'night_shift_run.sh check-claude' passes" >&2
  [ -f "$SPAWN_MARK" ] && return 0
```

**Nothing wrong with the Issue → drop the claim and let the next poll resume**
```bash
# SOURCE: scripts/night_shift_run.sh:355-356
    # Unknown state → drop the claim: the artifacts are on disk, so the next poll resumes here.
    snap="$(gather_snapshot "$n")" || { rc=$?; _release "$n"; return "$rc"; }
```

**Tests:** fixtures `mkretry` and `phase_of` in `scripts/night_shift_run.test.sh:353-362`, `drain_case` in
`scripts/night_shift_loop.test.sh:314-325`.

## Files to Change
| File | Action | Purpose |
|------|--------|---------|
| `scripts/loop_state.sh` | UPDATE | `count-red`; `set-phase` re-arms it |
| `scripts/night_shift_run.sh` | UPDATE | Use `count-red`; recognise a usage limit, rc 8, release, wait, push |
| `scripts/night_shift_loop.sh` | UPDATE | No session before the recorded time; rc 8 is called `usage limit` |
| `scripts/loop_state.test.sh` | UPDATE | (q) |
| `scripts/night_shift_run.test.sh` | UPDATE | (C8), (C9) |
| `scripts/night_shift_loop.test.sh` | UPDATE | (D9), (D9b), a fake executor that hits a limit |
| `.agents/reports/night-shift-loop-runbook.md` | UPDATE | §7: what the operator does (nothing), with a grounded check |
| `.agents/reports/night-shift-usage-limit-report.md` | CREATE | The report |

## Tasks
Take each hunk from Appendix A. In every task with code: tests first, see them fail, then the code.

### Task 1: One red gate is one attempt
- Files: `scripts/loop_state.sh`, `scripts/night_shift_run.sh` (the `count-red` call in `run()`, the
  `incr-attempts` line in `retry-replan`), and both test files ((q), (C8))
- Mirror: `scripts/loop_state.sh:68-77`
- Red: (C8) `want '1' got '3'`; (q) stops at `Unknown subcommand: count-red`
- Validate: `bash scripts/loop_state.test.sh` and `bash scripts/night_shift_run.test.sh` → rc 0. (C-fail)
  and (C-lost) pass unchanged.

### Task 2: The executor recognises a usage limit
- Files: `scripts/night_shift_run.sh`, `scripts/night_shift_run.test.sh` ((C9))
- Mirror: `scripts/night_shift_run.sh:185-190`. A blocked session keeps rc 7.
- Validate: `bash scripts/night_shift_run.test.sh` → rc 0

### Task 3: The loop waits
- Files: `scripts/night_shift_loop.sh`, `scripts/night_shift_loop.test.sh` ((D9), (D9b))
- Mirror: `scripts/night_shift_loop.sh:199-202` (the kill-switch check, which stays first)
- Validate: `bash scripts/night_shift_loop.test.sh` → rc 0

### Task 4: Runbook
- File: `.agents/reports/night-shift-loop-runbook.md`
- Validate: run the new grounding block (its fakes come from §3) and see
  `rc=0 dispatched=0 waiting=1`, then `rc=0 dispatched=1 waiting=0`

### Task 5: Prove it, then the report
- File: `.agents/reports/night-shift-usage-limit-report.md`
- Run Appendix B in both modes at the same time, and the breaks in Appendix C, each in its own clone.
- Create the report with the observed output.
- Validate: `bash .claude/validate.sh` → rc 0

## Validation
- All `scripts/*.test.sh` → rc 0. They do not depend on each other, so run them at the same time.
- `bash .claude/validate.sh` → rc 0 once the report exists.
- E2E: Appendix B gives the results in its table. It needs no login and no credit.
- `/validate` Phase 3.5 re-runs the runbook's check blocks, because the runbook changed.
- PR body: `Closes #137` and a `## 變更說明` section.

## Acceptance Criteria
- [ ] All tasks completed; all suites and the gate pass
- [ ] A red `/validate` is counted once, however often the retry is interrupted; (C8) fails on `482b264`
- [ ] After a usage limit the Issue is picked up without a label edit, at the same phase
- [ ] One push per limit, and no session while waiting
- [ ] Other failures still leave the Issue claimed and reported
- [ ] Every external-behavior claim is VERIFIED by a probe, or carried as an explicit risk

## Appendix A — the tested diff
Against `482b264`. All 16 suites passed with it. Save it to a file and use `git apply`, whole or per task
with `--include=<file>`.

````diff
diff --git a/.agents/reports/night-shift-loop-runbook.md b/.agents/reports/night-shift-loop-runbook.md
index 028dbd3..30f45a5 100644
--- a/.agents/reports/night-shift-loop-runbook.md
+++ b/.agents/reports/night-shift-loop-runbook.md
@@ -239,15 +239,34 @@ The loop idles (polling every `POLL_INTERVAL` seconds) when the queue is empty.
 
 - **Stuck task** (executor left `in-progress`): one `Night Shift task stuck` push, then
   `select_issue` skips it. If the executor's rc is not 3 or 4, the pass also ends there, so a
-  usage limit, or a login that dies mid-run, strands one Issue per poll, not the whole queue. Un-stick by human
+  login that dies mid-run strands one Issue per poll, not the whole queue. Un-stick by human
   triage — fix the underlying issue, then `gh issue edit N --remove-label in-progress` to
   re-offer it.
 - **Blocked session** (executor rc 7, pushed as `blocked`): the session said it could not finish, e.g.
   the clone's `main` has uncommitted changes. The reason is a comment on the Issue and a `blocked:`
   line in the log. The pass ends there, because the next Issue would likely hit the same thing. Fix the
   cause **before** removing `in-progress`; the same phase then runs again.
-  A blocked *retry* has used up its attempt, like any retry that died; `loop_state.sh clear N` resets
-  the count.
+  A blocked or crashed *retry* runs again without using up another attempt: only a red `/validate`,
+  or a re-plan that wrote no new plan, counts.
+- **Usage limit** (executor rc 8, one `Night Shift usage limit` push per limit): nothing to do. The
+  Issue goes back in the queue, and every pass logs `usage limit: no session before <time>` until the
+  30 min wait is over. The next pass then tries the same phase again, and waits again if the limit still
+  holds. To try sooner, `rm "$NS_CLONE/.night-shift/usage-limit"`. To change the wait, set
+  `NIGHT_SHIFT_LIMIT_WAIT` (seconds).
+
+  **Grounding evidence** (fake `gh` and executor from §3, zero credit):
+  ```bash
+  LIMDIR=$(mktemp -d); echo $(( $(date +%s) + 600 )) > "$LIMDIR/usage-limit"
+  limit_probe() {
+    NIGHT_SHIFT_SYNC=0 NIGHT_SHIFT_GH="$PROBEDIR/gh-good" NIGHT_SHIFT_RUN="$PROBEDIR/run" \
+      NIGHT_SHIFT_STATE_DIR="$LIMDIR" bash scripts/night_shift_loop.sh drain > "$LIMDIR/out" 2>&1
+    echo "rc=$? dispatched=$(grep -c 'dispatch: #62' "$LIMDIR/out") waiting=$(grep -c 'usage limit: no session before' "$LIMDIR/out")"
+  }
+  limit_probe                                  # known-bad: the wait is not over
+  # → observed: rc=0 dispatched=0 waiting=1  ✓
+  rm "$LIMDIR/usage-limit"; limit_probe        # known-good: the file is gone
+  # → observed: rc=0 dispatched=1 waiting=0  ✓
+  ```
 - **Escalated task** (carries the `ESCALATED` marker + no `in-progress`, no open PR): also
   excluded by the terminal check. Clear via `loop_state.sh` + relabel `ready-for-agent` to
   re-try after human intervention.
diff --git a/scripts/loop_state.sh b/scripts/loop_state.sh
index 83d47ac..bed7ccb 100755
--- a/scripts/loop_state.sh
+++ b/scripts/loop_state.sh
@@ -27,7 +27,7 @@ cmd="${1:-}"
 task="${2:-}"
 
 if [ -z "$cmd" ] || [ -z "$task" ] && [ "$cmd" != "--help" ]; then
-  printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|verdict-file|clear> <task> [phase]\n' "$(basename "$0")" >&2
+  printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|count-red|verdict-file|clear> <task> [phase]\n' "$(basename "$0")" >&2
   exit 2
 fi
 
@@ -53,6 +53,7 @@ case "$cmd" in
       printf 'Usage: %s set-phase <task> <phase>\n' "$(basename "$0")" >&2
       exit 2
     fi
+    _write "$(_file "$task")" counted 0
     _write "$(_file "$task")" phase "$phase"
     ;;
   set-escalated)
@@ -75,9 +76,15 @@ case "$cmd" in
     _write "$(_file "$task")" attempts "$n"
     printf '%s\n' "$n"
     ;;
+  count-red)
+    # incr-attempts, once per recorded phase: until a retry finishes, every run reads the same red gate.
+    [ "$(_read_key "$(_file "$task")" counted)" = "1" ] && exit 0
+    bash "$0" incr-attempts "$task" >/dev/null
+    _write "$(_file "$task")" counted 1
+    ;;
   *)
     printf 'Unknown subcommand: %s\n' "$cmd" >&2
-    printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|verdict-file|clear> <task> [phase]\n' "$(basename "$0")" >&2
+    printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|count-red|verdict-file|clear> <task> [phase]\n' "$(basename "$0")" >&2
     exit 2
     ;;
 esac
diff --git a/scripts/loop_state.test.sh b/scripts/loop_state.test.sh
index 452f5f8..2ad4e62 100755
--- a/scripts/loop_state.test.sh
+++ b/scripts/loop_state.test.sh
@@ -132,6 +132,14 @@ rc=0
 bash "$STORE" clear task-p || rc=$?
 assert_eq "$rc" "0" "(p) clear absent task → rc 0 (idempotent)"
 
+# (q) count-red counts a recorded phase once; recording a phase again re-arms it.
+bash "$STORE" set-phase task-q validate
+for _ in 1 2 3; do bash "$STORE" count-red task-q; done
+assert_eq "$(bash "$STORE" get-attempts task-q)" "1" "(q) one red gate read three times → 1"
+bash "$STORE" set-phase task-q implement; bash "$STORE" set-phase task-q validate
+bash "$STORE" count-red task-q
+assert_eq "$(bash "$STORE" get-attempts task-q) $(bash "$STORE" get-phase task-q)" "2 validate" "(q) the next red gate → 2"
+
 # --- summary -------------------------------------------------------------------
 if [ "$FAILURES" -eq 0 ]; then
   echo "All tests passed."
diff --git a/scripts/night_shift_loop.sh b/scripts/night_shift_loop.sh
index 8ea0575..7f084a0 100755
--- a/scripts/night_shift_loop.sh
+++ b/scripts/night_shift_loop.sh
@@ -49,6 +49,7 @@ NOTIFY="${NIGHT_SHIFT_NOTIFY:-$SCRIPT_DIR/../.claude/hooks/notify.sh}"
 SYNC="${NIGHT_SHIFT_SYNC:-1}"
 SYNC_MARK="$NIGHT_SHIFT_STATE_DIR/sync-refused"   # refusal-streak marker (notify once)
 SPAWN_MARK="$NIGHT_SHIFT_STATE_DIR/spawner-refused"   # same, for a missing/stale claude
+LIMIT_MARK="$NIGHT_SHIFT_STATE_DIR/usage-limit"   # written by the executor: no session before this epoch
 
 # _log MSG — one log line, stamped with the local time: cron appends to one file that has no other
 # clock. Output of the executor, between `dispatch:` and `finished:`, is passed through as is.
@@ -112,6 +113,7 @@ _require_serial() {
 }
 
 _stopped() { [ -f "$STOP_FILE" ]; }
+_limited() { [ -f "$LIMIT_MARK" ] && [ "$(date +%s)" -lt "$(cat "$LIMIT_MARK")" ]; }
 
 # _gc_closed_states — poll-time GC (#97): drop <N>.state for any task whose Issue is
 # CLOSED (the same signal the dashboard uses). Keyed on Issue-CLOSED ONLY: a merged PR
@@ -200,6 +202,10 @@ drain() {
       _log "kill switch: $STOP_FILE present — stopping"
       return 0
     fi
+    if _limited; then
+      _log "usage limit: no session before $(date -d "@$(cat "$LIMIT_MARK")" '+%F %T')"
+      return 0
+    fi
     n="$(select_issue "$dispatched")"
     if [ -z "$n" ]; then
       # No selectable Issue remains that we haven't already dispatched this pass —
@@ -216,6 +222,8 @@ drain() {
       if [ -n "$dispatched" ]; then
         local stuck; stuck="$(select_issue)"
         [ -n "$stuck" ] && _log "no progress on #$stuck (still selectable after dispatch) — ending drain pass to back off" >&2
+      else
+        rm -f "$LIMIT_MARK"   # nothing left to retry, so the next usage limit is a new one
       fi
       return 0
     fi
@@ -234,6 +242,7 @@ drain() {
       0) outcome="ok" ;;
       3) outcome="capped" ;;             # MAX_ITERS stopped it: neither finished nor failed
       7) outcome="blocked" ;;            # the session said why, on the Issue
+      8) outcome="usage limit" ;;        # claim released; the next turn of this loop waits
       *) outcome="failed" ;;
     esac
     _log "finished: #$n — $outcome, executor rc=$rc, $((SECONDS - t0))s"
@@ -243,7 +252,7 @@ drain() {
     # Every later pass skips a claimed Issue, so this is the only point that can report it.
     "$NOTIFY" fail "Night Shift task stuck" "#$n: $outcome (executor rc=$rc) — left $CLAIM_LABEL; triage, then remove the label to re-offer" || true
     # 3 and 4 are the executor's verdict on this Issue. Anything else came from the session or
-    # its environment (login, usage limit, crash) and would strand the next Issue the same way.
+    # its environment (login, network, crash) and would strand the next Issue the same way.
     case "$rc" in 3|4) continue ;; esac
     _log "executor rc=$rc is not a verdict on #$n — ending drain pass before another Issue is claimed" >&2
     return 0
diff --git a/scripts/night_shift_loop.test.sh b/scripts/night_shift_loop.test.sh
index 7252d09..adbd153 100755
--- a/scripts/night_shift_loop.test.sh
+++ b/scripts/night_shift_loop.test.sh
@@ -120,6 +120,10 @@ case "$cmd" in
       # ready-and-unclaimed, so select_issue keeps returning it (H1 hot-spin bait).
       exit 4
     fi
+    if [ "${FAKE_RUN_LIMIT_N:-}" = "$n" ]; then   # usage limit: claim released, wait recorded
+      echo $(( $(date +%s) + 600 )) > "$NIGHT_SHIFT_STATE_DIR/usage-limit"
+      exit 8
+    fi
     if [ "${FAKE_RUN_FAIL_N:-}" = "$n" ]; then
       # failure: write claimed marker (executor kept in-progress); no pr-open
       [ -n "${RUN_STATE:-}" ] && : > "${RUN_STATE}/claimed-$n"
@@ -364,6 +368,30 @@ assert_contains "$OUT" "dispatch: #62" "(D8) recovered pass dispatches"
 [ -f "$WORK/state-d8/spawner-refused" ] && d8_m=present || d8_m=gone
 assert_eq "$d8_m" "gone" "(D8) recovery clears the refusal marker"
 
+# (D9) usage limit (rc 8) → the pass ends, and no pass starts a session until the wait is over.
+drain_case d9 FAKE_RUN_LIMIT_N=62
+assert_eq "$RC" "0" "(D9) usage limit → drain exits 0"
+assert_contains "$OUT" "finished: #62 — usage limit, executor rc=8" "(D9) its own outcome"
+assert_not_contains "$(cat "$TL")" "run 63" "(D9) next Issue not started against the same limit"
+assert_eq "$(cat "$NL")" "" "(D9) the loop adds no push of its own"
+drain_case d9
+assert_contains "$OUT" "usage limit: no session before" "(D9) a waiting pass says so"
+assert_not_contains "$(cat "$TL")" "run " "(D9) a waiting pass runs nothing"
+echo 1 > "$WORK/state-d9/usage-limit"   # the wait is over
+drain_case d9
+assert_contains "$OUT" "dispatch: #62" "(D9) the Issue is picked up again, no label edited"
+# an empty queue ends the streak, so a limit next week is pushed again
+echo 1 > "$WORK/state-d9/usage-limit"
+echo phase=plan > "$WORK/state-d9/99.state"   # its GC line gives an otherwise silent pass some output
+drain_case d9 FAKE_GH_TSV= FAKE_CLOSED=99
+[ -e "$WORK/state-d9/usage-limit" ] && d9_m=present || d9_m=gone
+assert_eq "$d9_m" "gone" "(D9) nothing left to retry → the old limit is forgotten"
+
+# (D9b) usage limit whose release did not stick → still reported as stuck.
+drain_case d9b FAKE_RUN_FAIL_N=62 FAKE_RUN_RC=8
+assert_contains "$(cat "$NL")" "Night Shift task stuck #62: usage limit" "(D9b) a claim left behind is pushed"
+assert_not_contains "$(cat "$TL")" "run 63" "(D9b) next Issue left unclaimed"
+
 # =============================================================================
 # Slice G — poll-time GC of closed-Issue loop state (drain sweep, #97)
 # =============================================================================
diff --git a/scripts/night_shift_run.sh b/scripts/night_shift_run.sh
index 1080628..6689b40 100755
--- a/scripts/night_shift_run.sh
+++ b/scripts/night_shift_run.sh
@@ -28,6 +28,7 @@
 #   NIGHT_SHIFT_TRIGGER_LABEL (default: ready-for-agent) the trigger label; #63 decided it stays `ready-for-agent` — ADR-0025
 #   NIGHT_SHIFT_CLAIM_LABEL   (default: in-progress)     claim label
 #   NIGHT_SHIFT_MAX_ITERS     (default: 3*K+6 = 15)      runaway safety cap; K = NIGHT_SHIFT_MAX_ATTEMPTS
+#   NIGHT_SHIFT_LIMIT_WAIT    (default: 1800)            seconds the loop waits after a usage limit
 set -euo pipefail
 
 SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
@@ -54,6 +55,8 @@ STORE="$SCRIPT_DIR/loop_state.sh"
 # State store shared with loop_state.sh; pin it to the clone root so every phase
 # writes to one place regardless of the dispatch cwd.
 export NIGHT_SHIFT_STATE_DIR="${NIGHT_SHIFT_STATE_DIR:-$ROOT/.night-shift}"
+LIMIT_WAIT="${NIGHT_SHIFT_LIMIT_WAIT:-1800}"
+LIMIT_MARK="$NIGHT_SHIFT_STATE_DIR/usage-limit"   # epoch before which the loop starts no session
 
 # --- gh helpers --------------------------------------------------------------
 # A read that fails is "unknown" (exit 6), never "no label" or "no PR": read as "no PR", a
@@ -187,10 +190,32 @@ claude_run() {  # dir cmd N [note for the session]
     echo "blocked: #$3 at ${2%% *} — $why" >&2
     "$GH" issue comment "$3" --body "Night Shift stopped at ${2%% *}: $why" >/dev/null \
       || echo "blocked: the reason could not be posted on #$3" >&2
+  elif [ "$rc" -ne 0 ] && _is_usage_limit "$out"; then
+    rc=8
+    _usage_limited "$3" "$out"
+  else
+    rm -f "$LIMIT_MARK"
   fi
   return "$rc"
 }
 
+# `api_error` is what claude 2.1.358 prints but is not documented; the message is. A temporary 429 has
+# neither, and stays an ordinary failure.
+_is_usage_limit() {  # json
+  jq -e '.is_error == true and (.api_error == "usage_limit_reached"
+         or ((.result // "") | test("^You.ve hit your .*limit")))' <<< "$1" >/dev/null 2>&1
+}
+# Nothing is wrong with the Issue, so drop the claim: the loop picks it up again, at the same phase,
+# after a fixed wait. Fixed, because a spend limit can come without a reset time, and a try that is too
+# early costs nothing. Push once per limit: a session that spent nothing hit the one already pushed.
+_usage_limited() {  # N json
+  if [ ! -f "$LIMIT_MARK" ] || jq -e '(.total_cost_usd // 0) > 0' <<< "$2" >/dev/null 2>&1; then
+    "$NOTIFY" fail "Night Shift usage limit" "#$1: $(jq -r '.result' <<< "$2" | head -n 1) — back in the queue, retried every $((LIMIT_WAIT / 60)) min" || true
+  fi
+  echo $(( $(date +%s) + LIMIT_WAIT )) > "$LIMIT_MARK"
+  _release "$1"
+}
+
 # The one way out for a phase that cannot be finished: nobody answers a headless session. The last
 # sentence keeps red gates on the retry ladder: without it, a real /validate reported a plan that
 # contradicts itself as blocked, and the re-plan that could fix it never ran.
@@ -265,9 +290,10 @@ dispatch() {  # decision N
 
 Write the new plan to this same file, because the next /implement is given its path: $pp"
       after="$(_sum "$pp")"
-      # No new plan there → leave the phase at `validate`: the gate still reads red, so the decider
-      # counts a failed attempt instead of paying for another /implement of the old plan.
+      # No new plan there → count a failed attempt and leave the phase at `validate`: the gate still
+      # reads red, so the decider moves on instead of paying for another /implement of the old plan.
       if [ -z "$after" ] || [ "$after" = "$before" ]; then
+        bash "$STORE" incr-attempts "$n" >/dev/null
         echo "re-plan: #$n wrote no new plan to $pp — counted as a failed attempt" >&2
         return 0
       fi
@@ -354,10 +380,10 @@ run() {
   for (( i = 1; i <= MAX_ITERS; i++ )); do
     # Unknown state → drop the claim: the artifacts are on disk, so the next poll resumes here.
     snap="$(gather_snapshot "$n")" || { rc=$?; _release "$n"; return "$rc"; }
-    # Advance attempt counter on red before the decider reads it, then re-gather
-    # so the snapshot forwarded to the decider reflects the incremented ATTEMPTS.
+    # Count the red gate (once) before the decider reads it, then re-gather
+    # so the snapshot forwarded to the decider reflects the new ATTEMPTS.
     if [ "$(_field "$snap" GATE)" = "red" ]; then
-      bash "$STORE" incr-attempts "$n" >/dev/null
+      bash "$STORE" count-red "$n"
       snap="$(gather_snapshot "$n")" || { rc=$?; _release "$n"; return "$rc"; }
     fi
     rc=0; decision="$(_decide "$snap")" || rc=$?
diff --git a/scripts/night_shift_run.test.sh b/scripts/night_shift_run.test.sh
index 8d29522..e8581ba 100755
--- a/scripts/night_shift_run.test.sh
+++ b/scripts/night_shift_run.test.sh
@@ -606,6 +606,56 @@ assert_eq "$(grep -c 'args=/' "$TL")" "1" "(C7) one session, not MAX_ITERS"
 assert_contains "$OUT" "blocked: #61 at /plan — main has uncommitted changes" "(C7) reason in the log"
 assert_not_contains "$(cat "$TL")" "--remove-label" "(C7) claim kept: a human has to look"
 
+# (C8) one red gate is one attempt, however often the retry after it is interrupted.
+mkretry c8; mkdir -p "$WT/.agents/reports"; : > "$WT/.agents/reports/foo-report.md"
+NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" clear 61
+NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
+TL="$WORK/tl-c8"; NL="$WORK/nlog-c8"; : > "$TL"; : > "$NL"; rcs=""
+for _ in 1 2 3; do
+  RC=0; NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_LABELS="ready-for-agent" TIMELINE="$TL" \
+    NOTIFY_LOG="$NL" NIGHT_SHIFT_NOTIFY="$BIN/notify" FAKE_RC=1 bash "$RUN" run 61 >/dev/null 2>&1 || RC=$?
+  rcs="$rcs$RC "
+done
+assert_eq "$rcs" "1 1 1 " "(C8) every interrupted retry fails"
+assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" get-attempts 61)" "1" "(C8) one red gate, one attempt"
+assert_eq "$(sed -n 's/.*args=\/\([a-z]*\) .*/\1/p' "$TL" | tr '\n' ' ')" "implement implement implement " "(C8) the same retry each time"
+assert_eq "$(cat "$NL")" "" "(C8) not escalated"
+
+# limit_run JSON [VAR=val…] — one drive of the fixture into a session that fails with JSON. Sets RC.
+limit_run() {
+  local json="$1"; shift; RC=0
+  env NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_LABELS="ready-for-agent" SIM_STATE="$SIM" \
+    NOTIFY_LOG="$NL" NIGHT_SHIFT_NOTIFY="$BIN/notify" FAKE_RC=1 FAKE_JSON="$json" "$@" \
+    bash "$RUN" run 61 >/dev/null 2>&1 || RC=$?
+}
+is_there() { [ -e "$1" ] && echo yes || echo no; }
+
+# (C9) usage limit → rc 8, claim released, same phase, a time to wait for, and one push per limit.
+# The JSON is what claude 2.1.358 printed against a fake API that answered with a real limit's headers.
+mkretry c9; mkdir -p "$WT/.agents/reports"; : > "$WT/.agents/reports/foo-report.md"
+NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
+SIM="$WORK/sim-c9"; mkdir -p "$SIM"; NL="$WORK/nlog-c9"; : > "$NL"
+LIMIT='{"is_error":true,"api_error_status":429,"api_error":"usage_limit_reached","total_cost_usd":0,"result":"You'"'"'ve hit your session limit · resets 12am (Asia/Taipei)"}'
+limit_run "$LIMIT" NIGHT_SHIFT_LIMIT_WAIT=600
+assert_eq "$RC $(phase_of "$ST")" "8 implement" "(C9) usage limit → exit 8, phase not recorded"
+assert_eq "$(is_there "$SIM/claimed")" "no" "(C9) claim released"
+left=$(( $(cat "$ST/usage-limit" 2>/dev/null || echo 0) - $(date +%s) ))
+[ "$left" -gt 500 ] && [ "$left" -le 600 ] && wait_ok=yes || wait_ok="no ($left)"
+assert_eq "$wait_ok" "yes" "(C9) next try is NIGHT_SHIFT_LIMIT_WAIT away"
+assert_contains "$(cat "$NL")" "resets 12am" "(C9) the push says which limit"
+limit_run "$LIMIT"
+assert_eq "$RC $(nlines "$NL")" "8 1" "(C9) the same limit again → no second push"
+limit_run "${LIMIT/\"total_cost_usd\":0/\"total_cost_usd\":1.5}"
+assert_eq "$RC $(nlines "$NL")" "8 2" "(C9) a session that got work done first hit a new limit → pushed"
+limit_run "${LIMIT/\"api_error\":\"usage_limit_reached\",/}"
+assert_eq "$RC" "8" "(C9) recognised by the documented message alone"
+NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" bash "$RUN" dispatch run-validate 61 >/dev/null 2>&1
+assert_eq "$(is_there "$ST/usage-limit")" "no" "(C9) a finished session ends the limit"
+# known-bad: a temporary 429 is not a usage limit → an ordinary failure, claim kept
+NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
+limit_run '{"is_error":true,"api_error_status":429,"total_cost_usd":0,"result":"API Error: Server is temporarily limiting requests (not your usage limit)"}'
+assert_eq "$RC $(is_there "$SIM/claimed") $(is_there "$ST/usage-limit")" "1 yes no" "(C9) temporary 429 → rc 1, claimed, no wait"
+
 # (C-fail) full failure-path drive: red gate → retry ladder → escalation → terminal no-op.
 # Validate never greens (SIM_FAIL_VALIDATE=1): plan+impl+val → red×1 (reimpl) →
 # val → red×2 (replan) → impl+val → red×3 (escalate) → noop. Second run is pure noop.
````

## Appendix B — end-to-end probe
The real loop, executor and `claude` against a fake API. Save both files outside the repo, then run
`bash e2e.sh <checkout> <work-dir> <srv.py> session 18761`, and the same with `plain429 18762`. The checkout's
changes must be committed, because the probe clones it. The fake `gh` has one claim flag for both Issues, so
in `plain429` the later passes print `skip: already claimed (#63)`.

Observed on 2027-01-01:

| Mode | First pass | Next poll | After the wait |
|---|---|---|---|
| `session` | executor rc=8, claimed=no pushes=1 sessions=1 | `no session before …`, pushes=1 sessions=1 | executor rc=8, claimed=no pushes=1 sessions=2 |
| `plain429` | executor rc=1, claimed=yes pushes=1 sessions=1 | pushes=1 sessions=1 | pushes=1 sessions=1 |

`srv.py`:
````python
import http.server,json,sys,time
mode=sys.argv[1]; port=int(sys.argv[2]); reset=int(time.time())+3*3600
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def _r(self):
        n=int(self.headers.get('content-length') or 0); self.rfile.read(n)
        with open(f'req-{mode}.log','a') as f: f.write(f'{self.command} {self.path}\n')
        if '/v1/messages' not in self.path:
            self.send_response(404); self.send_header('content-length','0'); self.end_headers(); return
        h={}; code=429; et='rate_limit_error'; msg='This request would exceed your account\'s rate limit. Please try again later.'
        if mode in('session','weekly'):
            c={'session':'five_hour','weekly':'seven_day'}[mode]; w={'session':'5h','weekly':'7d'}[mode]
            h={'anthropic-ratelimit-unified-status':'rejected','anthropic-ratelimit-unified-reset':str(reset),
               'anthropic-ratelimit-unified-representative-claim':c,
               f'anthropic-ratelimit-unified-{w}-status':'rejected',f'anthropic-ratelimit-unified-{w}-reset':str(reset),f'anthropic-ratelimit-unified-{w}-utilization':'1.0',
               'anthropic-ratelimit-unified-overage-status':'rejected','anthropic-ratelimit-unified-overage-disabled-reason':'org_level_disabled'}
        elif mode=='plain429': h={'retry-after':'1'}
        elif mode=='overloaded': code=529; et='overloaded_error'; msg='Overloaded'
        elif mode=='auth': code=401; et='authentication_error'; msg='invalid'
        b=json.dumps({'type':'error','error':{'type':et,'message':msg}}).encode()
        self.send_response(code); self.send_header('content-type','application/json'); self.send_header('content-length',str(len(b)))
        for k,v in h.items(): self.send_header(k,v)
        self.end_headers(); self.wfile.write(b)
    do_GET=do_POST=do_HEAD=_r
http.server.ThreadingHTTPServer(('127.0.0.1',port),H).serve_forever()
````

`e2e.sh`:
````bash
#!/usr/bin/env bash
# e2e.sh <checkout> <work-dir> <srv.py> <mode> <port> — the real loop, executor and claude against a fake
# API that answers every request with <mode>. No real login, no credit, no GitHub.
src="$1"; w="$2/$4"; srv="$3"; mode="$4"; port="$5"
mkdir -p "$w/bin" "$w/cfg" "$w/state"; cd "$w" || exit 9
git clone -q "$src" "$w/clone"
cat > bin/gh << 'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "issue list") printf '62\tready-for-agent%s\n63\tready-for-agent\n' "$([ -f "$W/claimed" ] && echo ,in-progress)" ;;
  "issue view") case "$*" in *state*) echo OPEN ;; *) echo ready-for-agent; [ -f "$W/claimed" ] && echo in-progress ;; esac ;;
  "issue edit") case "$*" in *--add-label*) : > "$W/claimed" ;; *--remove-label*) rm -f "$W/claimed" ;; esac ;;
  "pr list") echo '[]' ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\necho "$*" >> "$W/push.log"\n' > bin/notify
chmod +x bin/gh bin/notify; : > push.log
python3 "$srv" "$mode" "$port" & sp=$!
sleep 1
pass() {
  local before; before="$(wc -l < "req-$mode.log" 2>/dev/null || echo 0)"
  echo "--- $mode: $1"
  env -i PATH="$PATH" HOME="$w/cfg" W="$w" CLAUDE_CONFIG_DIR="$w/cfg" TZ=Asia/Taipei \
    ANTHROPIC_BASE_URL="http://127.0.0.1:$port" CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-dummy \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_MAX_RETRIES=1 NIGHT_SHIFT_SYNC=0 \
    NIGHT_SHIFT_GH="$w/bin/gh" NIGHT_SHIFT_NOTIFY="$w/bin/notify" NIGHT_SHIFT_STATE_DIR="$w/state" \
    timeout 50 bash clone/scripts/night_shift_loop.sh drain 2>&1
  echo "rc=$? claimed=$([ -f claimed ] && echo yes || echo no) pushes=$(wc -l < push.log) sessions=$(wc -l < state/usage.jsonl 2>/dev/null || echo 0)"
}
pass "first pass"
pass "next poll"
[ -f state/usage-limit ] && echo 1 > state/usage-limit
pass "after the wait"
cat push.log
kill "$sp"
````

## Appendix C — breaks that must turn a suite red
One changed line each, each in its own clone. The control, with no change, passed.

| Break | Suite | Observed |
|---|---|---|
| `count-red` ignores `counted` | run | rc 4, (C8) `want '1' got '3'` |
| `set-phase` does not reset `counted` | run | rc 14, (C-fail) `want '0' got '3'` |
| no `incr-attempts` after a lost re-plan | run | rc 3, (C-lost) `want '0' got '3'` |
| no `_release` after a limit | run | rc 5, (C9) claim released: `want 'no' got 'yes'` |
| push on every limited session | run | rc 2, (C9) `want '8 1' got '8 2'` |
| cost ignored | run | rc 1, (C9) `want '8 2' got '8 1'` |
| marker kept after another outcome | run | rc 2, (C9) `want 'no' got 'yes'` |
| any 429 is a usage limit | run | rc 1, (C9) `want '1 yes no' got '8 no yes'` |
| no message match | run | rc 2, (C9) `want '8' got '1'` |
| the loop does not wait | loop | rc 1, (D9) unexpected `run 63` |
| marker kept on an empty queue | loop | rc 1, (D9) `want 'gone' got 'present'` |
