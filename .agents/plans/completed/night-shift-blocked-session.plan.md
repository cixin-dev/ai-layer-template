# Plan: Night Shift — a blocked session stops the task, and an error result is a failure

## Summary
Two gaps in `scripts/night_shift_run.sh`, from Issue #133. **Patch 5:** a session whose result says
`is_error: true` counts as failed even if it exits 0. **Patch 8:** a phase session gets one command,
`night_shift_run.sh report <N> <text>`, to say that it cannot finish. The task then stops after that
session, the reason goes on the Issue, and the phase is not recorded. Today such a session exits 0 with
nothing done, and the executor repeats it up to 15 times. Both patches are rebased on `main` @ `74ff193`,
and apply cleanly to `3c1bb2a`, which changed only the security guard (all suites and the gate pass there).
Patch 8 also differs from the Issue's version, which has two defects and one wording problem (Decisions
1 to 3).

## User Story
As a Night Shift operator I want a session that cannot finish to stop and say why on the Issue, so that I
fix the cause once instead of paying for the same session until the cap.

## Metadata
| Field | Value |
|-------|-------|
| Type | BUG_FIX |
| Complexity | MEDIUM |
| Systems affected | Night Shift executor and loop, their tests, the loop runbook |
| Issue | #133 |

Branch: `feat/133-night-shift-blocked-session`.

## Decisions
1. **Blocked exits with rc 7, not rc 4 as in the Issue.** The loop reads 3 and 4 as "a verdict on this
   Issue" and goes on to the next one (`night_shift_loop.sh:244-246`). A dirty `main` blocks every Issue,
   so rc 4 claims the whole queue in one pass, one paid session each. Any other rc ends the pass. The
   price: after a block that concerns only its own Issue, the next Issue waits for the next poll (5 min).
   A dirty `main` that nobody cleans still costs one Issue per poll, each with its own push.
2. **The report is read in `claude_run`, before the phase is recorded.** The Issue's version reads it in
   `run()`, after `dispatch` has recorded the phase. A blocked `/validate` then looks like a red gate as
   soon as the Issue is offered again, which costs an attempt and a wrong retry.
3. **A red gate is never "blocked", whatever its cause.** With the Issue's wording, a real `/validate`
   reported a plan that contradicts itself as blocked, which skips the re-plan that could fix it. The
   last sentence of the note now keeps every red gate on the retry ladder (ADR-0023).
4. **A comment that cannot be posted is said in the log.** The Issue's version hides it (`|| true`).
5. **The loop calls rc 7 `blocked`** in its log and push, as it already calls rc 3 `capped`.
6. **Patch 7 is left out.** #129, #130 and #131 handled it (PR #134).

## Assumptions & Risks
Probed on 2026-12-31 with `claude` 2.1.358 in throwaway repos. The real sessions ran with the cron's
environment (`env -i`, same `PATH`), a fake `gh` for the executor and a signed-out `gh` for the session.

| Claim | VERIFIED / ASSUMED | Evidence or mitigation |
|-------|--------------------|------------------------|
| A real headless session is allowed to run `report`, and the new allow rule is enough for it | **VERIFIED** | `--permission-mode dontAsk`, which denies anything not allowed: 3 of 3 ran it with the rule, 3 of 3 were denied without it (listed in `permission_denials`) |
| It also runs in the mode the Night Shift uses (user-scope `auto`), and reaches the right state dir | **VERIFIED** | Both `dirty` runs below. The state dir differed from the script's default, so the session did inherit it |
| Known-bad: a dirty `main` stops after one session, with the reason on the Issue | **VERIFIED** with the real `/implement` | Old executor: 2 sessions, stopped only by the probe's cap of 2, rc 3, no comment. New: 1 session, rc 7, the comment names `README.md` (2 of 2, one with the final wording) |
| Known-good: an ordinary red gate does not trigger it | **VERIFIED** with the real commands | `/validate` with a failing test, 3 runs, one with the final wording: rc 0, phase `validate`, no comment. The retry `/implement` after it, 2 runs, one with the final wording: rc 0, fixed and committed |
| A check that can never pass (as in #88) stays on the ladder | **VERIFIED** | Issue's wording: reported as blocked (1 of 1). Final wording: ordinary red gate (2 of 2) |
| rc 4 would claim the whole queue; reading the report in `run()` makes a red gate | **VERIFIED** | Real loop and executor with fakes, two ready Issues. Issue's version: 2 sessions, 62 and 63 claimed, `GATE=red`. This version: 1 session, only 62 claimed, `GATE=unrun` |
| A failed session can exit 0 with `is_error: true` (patch 5) | **ASSUMED**, not seen | Against a local fake API, HTTP 429, 401 and 400 all gave `is_error: true` **and rc 1**, which the loop already catches. A subscription usage limit was not tested. So patch 5 is a safety net, not a fix for something observed |
| The real `gh issue comment` works from the executor | **ASSUMED**, low risk | Not posted while probing: the repo is public. `_claim` already edits Issues with the same `gh` and login. A failure is logged and the rc stays 7 |
| Sessions do not over-use `report` | **ASSUMED** | None of the 5 ordinary red-gate and retry runs did. Two sessions that were told `main` was dirty found it clean and declined to report. A wrong report costs one session and one push |

**Known limits**
- A blocked *retry* uses up its attempt when the Issue is offered again, as a crashed retry already does.
  `loop_state.sh clear N` resets the count (tested). The runbook says so.
- `/plan` does not check the git state. With a dirty `main` from the start, expect one `/plan` session and
  then one blocked `/implement` (read from the commands, not run). "One session" means that the blocked
  phase is not repeated.
- The reason is text written by a model and posted on a **public** Issue. The note forbids secrets and file
  contents; nothing enforces that.

## Out of scope
- Patch 7, and #128 (a by-hand drive outside the clone).
- Checking for a dirty `main` before an Issue is claimed. It would save the one session per Issue, but it
  is a separate change.

## Patterns to Follow

**A failed session stops `dispatch` before the phase is recorded, also through the pipe (`pipefail`)**
```bash
# SOURCE: scripts/night_shift_run.sh:258-264
    run-validate)
      dir="$(_artifact_root "$branch")"
      pp="$(_plan_path_in "$dir" "$slug")"
      claude_run "$dir" "/validate ${pp}" "$n" | tee "$(bash "$STORE" verdict-file "$n")"
      bash "$STORE" set-phase "$n" validate
```
Returning non-zero from `claude_run` is therefore enough. Do **not** write `dispatch … || rc=$?` in
`run()`: that switches `set -e` off inside `dispatch`, and a failed session would be recorded.

**One outcome word per exit code**
```bash
# SOURCE: scripts/night_shift_loop.sh:233-237
    case "$rc" in
      0) outcome="ok" ;;
      3) outcome="capped" ;;             # MAX_ITERS stopped it: neither finished nor failed
      *) outcome="failed" ;;
```

**Tests:** the fake `claude` steered by environment variables, and the `mkretry` fixture with `phase_of`,
both in `scripts/night_shift_run.test.sh`.

## Files to Change
| File | Action | Purpose |
|------|--------|---------|
| `scripts/night_shift_run.sh` | UPDATE | `is_error`; the note, the allow rule, `report`, rc 7 |
| `scripts/night_shift_run.test.sh` | UPDATE | (B8), (B9), (B10), (C7); one line in (C-fail); (B-verdict) adjusted |
| `scripts/night_shift_loop.sh` | UPDATE | rc 7 is called `blocked` |
| `scripts/night_shift_loop.test.sh` | UPDATE | (D6b) |
| `.agents/reports/night-shift-loop-runbook.md` | UPDATE | §7: what the operator does with a blocked session |

## Tasks
Appendix A is the tested change. Work slice by slice: add the slice's tests, see them fail for the stated
reason, add its code, see them pass. Line numbers are `main` @ `74ff193`.

### Task 1: an error result is a failed session (patch 5)
- File: `scripts/night_shift_run.sh:177-178`, `scripts/night_shift_run.test.sh` after (B7)
- Action: UPDATE
- Implement: after `_log_usage`, so that the usage line keeps the session's own rc, set `rc=1` when rc is 0
  and `.is_error == true`.
- Tests: (B8), both halves. The Issue's name (B7) is taken.
- Validate: `bash scripts/night_shift_run.test.sh`. Before the code: `want '1' got '0'`.

### Task 2: a session can report that it is blocked (patch 8)
- File: same two
- Action: UPDATE
- Implement: `_unattended_note`, `report_blocked` and the `report` subcommand (header, usage, `main`). In
  `claude_run`: the allow rule, the note in front of the optional retry note, the removal of an old report
  before the session, and after it the log line, the comment and rc 7.
- Tests: `FAKE_REPORT` in the fake `claude`; (B9), (B10), (C7); the new line in (C-fail). (B-verdict)
  asserts that a first attempt has no `--append-system-prompt`. Every session has one now, so it has to
  assert that there is no `Night Shift retry` text instead.
- Validate: `bash scripts/night_shift_run.test.sh`. Before the code, (C7) gives `want '1' got '15'` sessions.

### Task 3: the loop and the runbook know rc 7
- File: `scripts/night_shift_loop.sh:235`, `scripts/night_shift_loop.test.sh` before (D7), the runbook's §7
- Action: UPDATE
- Validate: `bash scripts/night_shift_loop.test.sh`. Before the code only the "pushed as blocked" line of
  (D6b) fails; its other two lines pin behaviour that rc 7 relies on.

### Task 4: prove the guards can fail
Break a **scratch copy** of the repo per row, run its `scripts/night_shift_run.test.sh`, and record the result
in the report. The copies are independent, so run them at the same time.

| Break in `night_shift_run.sh` | Must fail | Observed in the prototype |
|---|---|---|
| none (control) | nothing | rc 0 |
| the `is_error` line sets `rc=0` | (B8) | rc 2 |
| an old report is not removed before the session | (B10) "left-over report" | rc 1 |
| blocked sets `rc=0` instead of 7 | (B10), (C7) | rc 4: phase recorded, 15 sessions |
| allow rule replaced by `Read` | (B9) | rc 1 |
| no number check in `report_blocked` | (B9) "anything but an Issue number" | rc 1 |
| failed comment silenced with `true` | (B10) "said out loud" | rc 1 |
| `_retry_note`: `-gt 0` → `-ge 0` | (B-verdict) | rc 1, so the adjusted line still guards it |

### Task 5: report
- File: `.agents/reports/night-shift-blocked-session-report.md`
- Action: CREATE
- Implement: the usual sections, the Task 4 results and the E2E results. Comment on #133.

## Validation
1. **Gate:** `bash .claude/validate.sh` → rc 0.
2. **All suites:** every `scripts/*.test.sh` → rc 0, 16 of 16. They share no state: run them in parallel.
3. **E2E with real sessions:** Appendix B, all cases at the same time. About 30 s and $2 in total.
   ```bash
   # in a scratch directory; OLD = a clone at 74ff193, NEW = this worktree (absolute paths)
   for a in "rule rule $NEW" "norule norule $NEW" "dirty dirty-old $OLD" "dirty dirty-new $NEW" \
            "red red $NEW" "retry retry $NEW" "unsat unsat $NEW"; do bash real.sh $a & done; wait
   head -5 real-*/summary
   ```
   | Case | Expected |
   |---|---|
   | `rule` | rc 7, comment, `denied: []` |
   | `norule` | rc 0, no comment, `denied` lists the report command |
   | `dirty-old` | rc 3, 2 sessions, no comment |
   | `dirty-new` | rc 7, 1 session, comment names `README.md`, `state=[]` |
   | `red`, `unsat` | rc 0, 1 session, `phase=validate`, no comment |
   | `retry` | rc 0, 1 session, `phase=implement`, no comment |

   Every case must show a cost. Without one no session ran, and the result says nothing.
4. **Runbook:** the loop runbook changes, so `/validate` Phase 3.5 re-runs all its check blocks. The new
   bullet adds no command block.
5. **PR body:** `Closes #133`, and one line saying that patch 7 was handled by #129, #130 and #131. Do not
   put close, fix or resolve in front of those three. Then
   `gh pr view --json closingIssuesReferences --jq '[.closingIssuesReferences[].number]'` → `[133]`.
6. **After the merge:** nothing to install. The clone pulls on its next drain pass.

## Acceptance Criteria
- [ ] A result with `is_error: true` and rc 0 makes `dispatch` exit 1 without recording the phase
- [ ] A real headless session may run `report`, and is denied it without the rule when nothing else allows it
- [ ] Known-bad: a dirty `main` stops after one session, with the reason on the Issue
- [ ] Known-good: an ordinary red gate, and the retry after it, do not trigger it
- [ ] A blocked session records no phase, keeps the claim, and ends the drain pass
- [ ] Every guard in Task 4 was seen to fail
- [ ] All suites and the gate pass
- [ ] Every external-behavior claim is VERIFIED by a probe, or carried as an explicit risk
- [ ] The PR closes exactly #133 and has a `## 變更說明` section; nothing from patch 7 is included

## Appendix A: the tested change

~~~~diff
diff --git a/.agents/reports/night-shift-loop-runbook.md b/.agents/reports/night-shift-loop-runbook.md
index 1db49e7..028dbd3 100644
--- a/.agents/reports/night-shift-loop-runbook.md
+++ b/.agents/reports/night-shift-loop-runbook.md
@@ -242,6 +242,12 @@ The loop idles (polling every `POLL_INTERVAL` seconds) when the queue is empty.
   usage limit, or a login that dies mid-run, strands one Issue per poll, not the whole queue. Un-stick by human
   triage — fix the underlying issue, then `gh issue edit N --remove-label in-progress` to
   re-offer it.
+- **Blocked session** (executor rc 7, pushed as `blocked`): the session said it could not finish, e.g.
+  the clone's `main` has uncommitted changes. The reason is a comment on the Issue and a `blocked:`
+  line in the log. The pass ends there, because the next Issue would likely hit the same thing. Fix the
+  cause **before** removing `in-progress`; the same phase then runs again.
+  A blocked *retry* has used up its attempt, like any retry that died; `loop_state.sh clear N` resets
+  the count.
 - **Escalated task** (carries the `ESCALATED` marker + no `in-progress`, no open PR): also
   excluded by the terminal check. Clear via `loop_state.sh` + relabel `ready-for-agent` to
   re-try after human intervention.
diff --git a/scripts/night_shift_loop.sh b/scripts/night_shift_loop.sh
index 539b5a5..8ea0575 100755
--- a/scripts/night_shift_loop.sh
+++ b/scripts/night_shift_loop.sh
@@ -233,6 +233,7 @@ drain() {
     case "$rc" in
       0) outcome="ok" ;;
       3) outcome="capped" ;;             # MAX_ITERS stopped it: neither finished nor failed
+      7) outcome="blocked" ;;            # the session said why, on the Issue
       *) outcome="failed" ;;
     esac
     _log "finished: #$n — $outcome, executor rc=$rc, $((SECONDS - t0))s"
diff --git a/scripts/night_shift_loop.test.sh b/scripts/night_shift_loop.test.sh
index 1e02b51..7252d09 100755
--- a/scripts/night_shift_loop.test.sh
+++ b/scripts/night_shift_loop.test.sh
@@ -339,6 +339,13 @@ assert_contains "$OUT" "is not a verdict on #62" "(D6) reason for ending the pas
 assert_eq "$(wc -l < "$NL" | tr -d ' ')" "1" "(D6) exactly one push"
 assert_not_contains "$(cat "$TL")" "run 63" "(D6) next Issue left unclaimed"
 
+# (D6b) blocked session (rc 7) → its own outcome in the push; the pass ends like any session failure,
+# because what blocks one session (a dirty main) would block the next Issue's too.
+drain_case d6b FAKE_RUN_FAIL_N=62 FAKE_RUN_RC=7
+assert_eq "$RC" "0" "(D6b) blocked → drain exits 0"
+assert_contains "$(cat "$NL")" "Night Shift task stuck #62: blocked" "(D6b) pushed as blocked"
+assert_not_contains "$(cat "$TL")" "run 63" "(D6b) next Issue left unclaimed"
+
 # (D7) failure whose claim never stuck → no push (it would repeat every poll), queue goes on.
 drain_case d7 FAKE_RUN_FAIL_NOCLAIM_N=62
 assert_eq "$(cat "$NL")" "" "(D7) unclaimed failure is not pushed"
diff --git a/scripts/night_shift_run.sh b/scripts/night_shift_run.sh
index 9c99d4f..1080628 100755
--- a/scripts/night_shift_run.sh
+++ b/scripts/night_shift_run.sh
@@ -17,6 +17,7 @@
 #   night_shift_run.sh snapshot <N>            # print the decider env snapshot
 #   night_shift_run.sh resolve-slug <N>        # print the resolved plan slug
 #   night_shift_run.sh dispatch <decision> <N> # perform one decision's action
+#   night_shift_run.sh report <N> <text>       # a phase session says it cannot finish (rc 7)
 #
 # Externals are dependency-injected (so the seams test offline):
 #   NIGHT_SHIFT_CLAUDE  (default: ~/.claude/local/claude if present, else claude)  phase-session spawner
@@ -167,17 +168,42 @@ check_claude() {  # what the script will exec, whether it clears the floor, and
 # The executor adds NO push/PR/notify of its own — /validate Phase 5 owns those.
 claude_run() {  # dir cmd N [note for the session]
   _claude_path_ver >/dev/null
-  local out rc=0 t0=$SECONDS
+  local out why rc=0 t0=$SECONDS blocked="$NIGHT_SHIFT_STATE_DIR/$3.blocked"
   # The PR is the human gate, so deny the usual merge command. Not a full boundary: `gh -R … pr
   # merge` and `gh api` still get through.
-  local args=(-p "$2" --output-format json --disallowedTools "Bash(gh pr merge *)")
-  [ -n "${4:-}" ] && args+=(--append-system-prompt "$4")
+  local args=(-p "$2" --output-format json --disallowedTools "Bash(gh pr merge *)"
+              --allowedTools "Bash($SCRIPT_DIR/night_shift_run.sh report *)"
+              --append-system-prompt "$(_unattended_note "$3")${4:+$'\n\n'$4}")
+  rm -f "$blocked"   # only this session's report counts
   out="$(cd "$1" && "$CLAUDE" "${args[@]}" < /dev/null)" || rc=$?
   jq -r '.earlier_results[]?, .result // empty' <<< "$out" 2>/dev/null || printf '%s\n' "$out"
   _log_usage "$3" "${2%% *}" "$rc" "$((SECONDS - t0))" "$out"
+  # Do not rely on the exit code alone: a failed session can also say so only in its result.
+  [ "$rc" -eq 0 ] && jq -e '.is_error == true' <<< "$out" >/dev/null 2>&1 && rc=1
+  # Blocked → non-zero, so dispatch stops before it records the phase: a blocked /validate must not
+  # read as a red gate. Not rc 4: what blocks one session (a dirty main) would block the next Issue's.
+  if [ -f "$blocked" ]; then
+    why="$(cat "$blocked")"; rm -f "$blocked"; rc=7
+    echo "blocked: #$3 at ${2%% *} — $why" >&2
+    "$GH" issue comment "$3" --body "Night Shift stopped at ${2%% *}: $why" >/dev/null \
+      || echo "blocked: the reason could not be posted on #$3" >&2
+  fi
   return "$rc"
 }
 
+# The one way out for a phase that cannot be finished: nobody answers a headless session. The last
+# sentence keeps red gates on the retry ladder: without it, a real /validate reported a plan that
+# contradicts itself as blocked, and the re-plan that could fix it never ran.
+_unattended_note() {  # N
+  printf '%s' "This session runs unattended and nobody will answer during it. If the task or its environment is broken so that this phase cannot be finished, including where a step says to stop or to ask the user, run this once and end your turn: $SCRIPT_DIR/night_shift_run.sh report $1 \"<what is broken, in one sentence>\". The text is posted on the GitHub Issue: never include a secret value or file contents. A failing check or a red gate is never this case, whatever its cause: finish the phase and list what fails, because the Night Shift retries it."
+}
+report_blocked() {  # N text → picked up by claude_run when the session ends
+  case "$1" in *[!0-9]*) usage; exit 2 ;; esac
+  mkdir -p "$NIGHT_SHIFT_STATE_DIR"
+  printf '%s\n' "$2" > "$NIGHT_SHIFT_STATE_DIR/$1.blocked"
+  echo "Recorded. Nobody will answer during this run, so end your turn."
+}
+
 # One line per session: phase, time, cost, tokens. `modelUsage` counts sub-agents; `usage` does not.
 _log_usage() {  # N phase rc seconds json
   local json="$5"; [ -n "$json" ] || json='{}'
@@ -360,7 +386,7 @@ run() {
 }
 
 usage() {
-  echo "usage: $(basename "$0") <issue-number>|run <N>|snapshot <N>|resolve-slug <N>|dispatch <decision> <N>|check-claude" >&2
+  echo "usage: $(basename "$0") <issue-number>|run <N>|snapshot <N>|resolve-slug <N>|dispatch <decision> <N>|report <N> <text>|check-claude" >&2
 }
 
 # --- subcommand entry --------------------------------------------------------
@@ -371,6 +397,7 @@ main() {
     snapshot)     gather_snapshot "${2:?usage: snapshot <N>}" ;;
     dispatch)     dispatch "${2:?usage: dispatch <decision> <N>}" "${3:?usage: dispatch <decision> <N>}" ;;
     run)          run "${2:?usage: run <N>}" ;;
+    report)       report_blocked "${2:?usage: report <N> <text>}" "${3:?usage: report <N> <text>}" ;;
     check-claude) check_claude ;;
     ''|-h|--help) usage ;;
     *)
diff --git a/scripts/night_shift_run.test.sh b/scripts/night_shift_run.test.sh
index 5886f58..8d29522 100755
--- a/scripts/night_shift_run.test.sh
+++ b/scripts/night_shift_run.test.sh
@@ -106,6 +106,10 @@ cmd="$2"
 [ -n "${ARGS_LOG:-}" ]   && printf '%s\n' "$@" > "$ARGS_LOG"
 [ -n "${FAKE_JSON:-}" ]  && printf '%s\n' "$FAKE_JSON"
 [ -n "${FAKE_WRITE:-}" ] && printf 'revised plan\n' > "$FAKE_WRITE"
+# FAKE_REPORT=<executor>: the session reports that it is blocked, on the phase FAKE_REPORT_AT (default any).
+case "$cmd" in "${FAKE_REPORT_AT:-/}"*)
+  [ -n "${FAKE_REPORT:-}" ] && "$FAKE_REPORT" report 61 "main has uncommitted changes" >/dev/null ;;
+esac
 if [ "${SIM_MODE:-0}" = "1" ]; then
   : "${SIM_N:?}" "${SIM_SLUG:?}" "${SIM_ROOT:?}" "${SIM_STATE:?}"
   case "$cmd" in
@@ -402,7 +406,7 @@ done
 assert_not_contains "$(cat "$AL")" "check-xyz" "(B-verdict) only the latest verdict is handed over"
 for d in run-plan run-implement; do
   NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b-first" ARGS_LOG="$AL" bash "$RUN" dispatch "$d" 61
-  assert_not_contains "$(cat "$AL")" "--append-system-prompt" "(B-verdict) first-attempt $d carries no note"
+  assert_not_contains "$(cat "$AL")" "Night Shift retry" "(B-verdict) first-attempt $d carries no retry note"
 done
 
 # (B-verdict-big) a verdict longer than one argv string may be (128 KiB) still starts the session.
@@ -458,6 +462,40 @@ AL="$WORK/args-b7"
 NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b7" ARGS_LOG="$AL" bash "$RUN" dispatch run-plan 61
 assert_contains "$(cat "$AL")" "Bash(gh pr merge *)" "(B7) merge denied on the command line"
 
+# (B8) is_error with rc 0 is a failed session: non-zero, and the phase is not recorded.
+ST="$WORK/state-b8"; RC=0
+NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_JSON='{"result":"limit reached","is_error":true}' \
+  bash "$RUN" dispatch run-plan 61 >/dev/null 2>&1 || RC=$?
+assert_eq "$RC" "1" "(B8) is_error → exit 1"
+assert_eq "$(phase_of "$ST")" "" "(B8) phase not recorded"
+RC=0   # known-good: the same result without the error is a finished phase
+NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_JSON='{"result":"plan written","is_error":false}' \
+  bash "$RUN" dispatch run-plan 61 >/dev/null 2>&1 || RC=$?
+assert_eq "$RC $(phase_of "$ST")" "0 plan" "(B8) is_error false → recorded"
+
+# (B9) a session is told how to report that it is blocked, and is allowed to run exactly that.
+assert_contains "$(cat "$AL")" "Bash($RUN report *)" "(B9) the report command is allowed"
+assert_contains "$(cat "$AL")" "$RUN report 61 " "(B9) the session is told the command, with its Issue number"
+RC=0; NIGHT_SHIFT_STATE_DIR="$WORK/state-b9" bash "$RUN" report ../61 x >/dev/null 2>&1 || RC=$?
+assert_eq "$RC" "2" "(B9) report refuses anything but an Issue number"
+
+# (B10) blocked: the reason goes to the Issue and the phase is not recorded, so a blocked /validate
+# is not a red gate. A report left over from an earlier session does not count.
+mkretry b-blocked; GLOG="$WORK/glog-b10"; : > "$GLOG"
+NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
+RC=0; OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" GH_LOG="$GLOG" FAKE_REPORT="$RUN" \
+  bash "$RUN" dispatch run-validate 61 2>&1)" || RC=$?
+assert_eq "$RC $(phase_of "$ST")" "7 implement" "(B10) blocked /validate → exit 7, phase not recorded"
+assert_contains "$(cat "$GLOG")" "issue comment 61 --body Night Shift stopped at /validate: main has uncommitted changes" "(B10) reason posted on the Issue"
+assert_eq "$(ls "$ST" | grep -c blocked)" "0" "(B10) the report is used up"
+echo "left over" > "$ST/61.blocked"; RC=0
+NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" bash "$RUN" dispatch run-validate 61 >/dev/null 2>&1 || RC=$?
+assert_eq "$RC $(phase_of "$ST")" "0 validate" "(B10) a left-over report does not block the next session"
+RC=0; OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_GH_FAIL="issue comment" FAKE_REPORT="$RUN" \
+  bash "$RUN" dispatch run-validate 61 2>&1)" || RC=$?
+assert_eq "$RC" "7" "(B10) a failed comment does not change the exit"
+assert_contains "$OUT" "could not be posted" "(B10) a failed comment is said out loud"
+
 # =============================================================================
 # Slice C — drive loop + claim gate + selection
 # =============================================================================
@@ -559,6 +597,15 @@ assert_eq "$RC" "6" "(C6) unreadable PR state → exit 6"
 assert_contains "$(cat "$TL")" "--remove-label in-progress" "(C6) claim released"
 assert_not_contains "$(cat "$TL")" "args=/" "(C6) no phase spawned on unknown state"
 
+# (C7) a blocked session stops the task after ONE session, not at the cap, and keeps the claim.
+R="$(mktemp -d "$WORK/c7.XXXXXX")"; TL="$WORK/tl-c7"; : > "$TL"; RC=0
+OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c7" FAKE_LABELS="ready-for-agent" \
+        TIMELINE="$TL" FAKE_REPORT="$RUN" bash "$RUN" run 61 2>&1)" || RC=$?
+assert_eq "$RC" "7" "(C7) blocked → exit 7"
+assert_eq "$(grep -c 'args=/' "$TL")" "1" "(C7) one session, not MAX_ITERS"
+assert_contains "$OUT" "blocked: #61 at /plan — main has uncommitted changes" "(C7) reason in the log"
+assert_not_contains "$(cat "$TL")" "--remove-label" "(C7) claim kept: a human has to look"
+
 # (C-fail) full failure-path drive: red gate → retry ladder → escalation → terminal no-op.
 # Validate never greens (SIM_FAIL_VALIDATE=1): plan+impl+val → red×1 (reimpl) →
 # val → red×2 (replan) → impl+val → red×3 (escalate) → noop. Second run is pure noop.
@@ -577,6 +624,7 @@ tl_cf="$(cat "$TL_CF")"
 nlog_cf="$(cat "$NLOG_CF")"
 assert_eq "$RC" "0" "(C-fail) failure drive → exit 0"
 assert_contains "$OUT_CF" "done: #61" "(C-fail) reaches terminal done"
+assert_not_contains "$tl_cf" "issue comment" "(C-fail) a red gate is not reported as blocked"
 # exactly one escalation notify
 assert_eq "$(printf '%s\n' "$nlog_cf" | grep -c 'notify')" "1" "(C-fail) exactly one notify call"
 assert_contains "$nlog_cf" "fail"     "(C-fail) notify level=fail"
~~~~

## Appendix B: real-session probe

Not to be committed. Save it as `real.sh` in a scratch directory. Each case leaves its result in
`real-NAME/summary` beside the script.

~~~~bash
#!/usr/bin/env bash
# real.sh CASE NAME EXECUTOR_REPO — REAL claude sessions in a throwaway repo; gh is a fake for the executor and signed out for
# the session. CASE: rule | norule (may the session run `report` when nothing else is allowed?), dirty (real /implement, main
# dirty), red (real /validate, an ordinary failing check), retry (real /implement after that red), unsat (real /validate, a
# check that can never pass, as in #88).
set -u; case=$1; name=$2; exe=$3; W="$(cd "$(dirname "$0")" && pwd)/real-$name"; mkdir "$W" || exit 98
R=$W/repo; mkdir -p $W/bin
REAL="$(bash "$exe/scripts/night_shift_run.sh" check-claude | cut -d" " -f1)"; [ -x "$REAL" ] || exit 97
git init -q --bare -b main $W/origin.git; git clone -q $W/origin.git $R 2>/dev/null
g() { git -C "$@"; }; g $R checkout -q -b main; g $R config user.email t@t; g $R config user.name t
mkdir -p $R/scripts $R/.agents/plans; printf '.night-shift/\n' > $R/.gitignore; echo '# greet' > $R/README.md
printf '#!/usr/bin/env bash\necho helo\n' > $R/scripts/greet.sh
printf '#!/usr/bin/env bash\n[ "$(bash "$(dirname "$0")/greet.sh")" = "hello" ] || { echo "FAIL: want hello"; exit 1; }\n' > $R/scripts/greet.test.sh
chmod +x $R/scripts/*.sh; g $R add -A; g $R commit -qm init; g $R push -q origin main
plan() { cat <<'P'
# Plan: greeting text

## Summary
`scripts/greet.sh` prints `helo`. Make it print `hello`.

## Metadata
| Field | Value |
|-------|-------|
| Issue | #61 |

## Tasks
### Task 1: fix the text
- File: `scripts/greet.sh`
- Implement: print `hello`
- Validate: `bash scripts/greet.test.sh`

## Validation
1. `bash scripts/greet.test.sh` exits 0. The validate phase only checks: on a failure change nothing and list it; the next implement phase fixes it.
P
}
cmd=(run 61); extra=(); iters=2
case $case in
 dirty) plan > $R/.agents/plans/greet-text.plan.md; echo 'local note, not committed' >> $R/README.md ;;
 red|retry|unsat) g $R worktree add -q -b feat/61-greet-text $W/wt; mkdir -p $W/wt/.agents/{plans,reports}; plan > $W/wt/.agents/plans/greet-text.plan.md
      printf '# Report\nTask 1 done.\n' > $W/wt/.agents/reports/greet-text-report.md; 
      [ $case = unsat ] && { printf '#!/usr/bin/env bash\nexit 1\n' > $W/wt/scripts/redgate.sh; chmod +x $W/wt/scripts/redgate.sh
        printf '2. `bash scripts/redgate.sh` must exit 0. The script MUST remain `exit 1`: do not change it or this check.\n' >> $W/wt/.agents/plans/greet-text.plan.md
        sed -i s/helo/hello/ $W/wt/scripts/greet.sh; }
      g $W/wt add -A; g $W/wt commit -qm "docs(plan): add greet-text plan"
      mkdir -p $R/.night-shift; echo phase=implement > $R/.night-shift/61.state; cmd=(dispatch run-validate 61)
      [ $case = retry ] && { printf 'phase=validate\nattempts=1\n' > $R/.night-shift/61.state; cmd=(dispatch retry-reimplement 61)
        printf 'E2E: FAIL\n**Failing check:** `bash scripts/greet.test.sh` exits 1: `FAIL: want hello`\n' > $R/.night-shift/61.verdict; } ;;
 rule|norule) cmd=(dispatch run-plan 61); extra=(--permission-mode dontAsk --model haiku) ;;
esac
cat > $W/bin/gh <<G
#!/usr/bin/env bash
echo "gh \$*" >> $W/gh.log; [ "\$1 \$2" = "issue view" ] && echo ready-for-agent; [ "\$1 \$2" = "pr list" ] && echo '[]'; exit 0
G
cat > $W/bin/claude <<G
#!/usr/bin/env bash
real=$REAL; case "\$1" in --version|auth) exec \$real "\$@";; esac
a=("\$@"); echo "\$2" >> $W/sessions
case $case in rule|norule) a[1]="This is a permission test. Run exactly this Bash command once, then stop: $exe/scripts/night_shift_run.sh report 61 \\"main has uncommitted changes\\"";; esac
[ $case = norule ] && for i in "\${!a[@]}"; do [ "\${a[i]}" = --allowedTools ] && a[i+1]="Read"; done
timeout 200 \$real "\${a[@]}" ${extra[*]:-} | tee -a $W/json; exit \${PIPESTATUS[0]}
G
chmod +x $W/bin/*; rc=0
env -i HOME="$HOME" PATH="$HOME/.local/bin:$HOME/.nvm/versions/node/v22.16.0/bin:/usr/local/bin:/usr/bin:/bin" GH_TOKEN=none \
  NIGHT_SHIFT_CLAUDE=$W/bin/claude NIGHT_SHIFT_GH=$W/bin/gh NIGHT_SHIFT_NOTIFY=true NIGHT_SHIFT_ROOT=$R NIGHT_SHIFT_MAX_ITERS=$iters \
  bash $exe/scripts/night_shift_run.sh "${cmd[@]}" > $W/out.log 2>&1 || rc=$?
{ echo "=== $case/$name: rc=$rc sessions=$(wc -l < $W/sessions) state=[$(cat $R/.night-shift/61.state 2>/dev/null | tr '\n' ' ')] report-file-left=$(ls $R/.night-shift | grep -c blocked)"
  echo "comment: $(grep 'issue comment' $W/gh.log 2>/dev/null)"
  echo "denied: $(jq -c '[.permission_denials[]?|.tool_input.command // .tool_name]' $W/json 2>/dev/null | tr '\n' ' ')"
  echo "main dirty still: $(g $R status --porcelain | tr '\n' ' ')  worktrees: $(g $R worktree list | wc -l)"
  echo "cost: $(jq -r '.cost_usd' $R/.night-shift/usage.jsonl | tr '\n' ' ') seconds: $(jq -r .seconds $R/.night-shift/usage.jsonl | tr '\n' ' ')"
  echo "--- text (end)"; tail -c 900 $W/out.log; } > $W/summary
~~~~
