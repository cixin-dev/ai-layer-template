# Plan: Night Shift — fix the retry hand-off

## Summary
When `/validate` ends red, the Night Shift retries in fresh sessions, but three things get lost
between them. A re-plan may be written under another file name, so the next `/implement` is given the
old plan (#129). The retry is not told what failed (#130). A rewritten plan can stay uncommitted, so
the PR carries the old one (#131). The fix is in the executor, `scripts/night_shift_run.sh`, so none
of the three depends on an agent noticing: it keeps the text of each `/validate` session and hands it
to every later `/plan` and `/implement` of that task; it gives the re-plan session the exact path that
`/implement` will read, and records the phase only if a new plan is there; and it commits that plan
itself. Three phase commands get one sentence each, so their text agrees with this.

## User Story
As a Night Shift operator I want each retry to start from what failed and to run the new plan, so that
the two retries before an escalation have a real chance of fixing the task.

## Metadata
| Field | Value |
|-------|-------|
| Type | BUG_FIX |
| Complexity | MEDIUM |
| Systems affected | Night Shift executor (`night_shift_run.sh`), state store (`loop_state.sh`), their tests, `/plan`, `/implement`, `/validate` |
| Issue | #129 |
| Also closes | #130, #131 |
| References only | #133 (patch 7 is the starting point; #133 stays open for patches 5 and 8) |

Branch: `feat/129-night-shift-retry-handoff`.

## Decisions
1. **The executor saves the verdict; `/validate` does not write a file (#130).** It already receives
   the session's text and only prints it to the log. Saving it needs no agent action and leaves the
   worktree clean. It goes to `.night-shift/<N>.verdict`, next to `<N>.state`: gitignored, survives a
   restart, removed by `loop_state.sh clear`, and so by the existing GC of closed Issues.
2. **The text goes in with `--append-system-prompt`, not as a path to read.** The file is outside the
   worktree, where a headless session may not be allowed to read. Capped at the last 20,000 bytes,
   because one argument may not exceed 128 KiB.
3. **"Is this a retry" means `attempts > 0`, not the decision name.** After a re-plan the next step is
   `run-implement`, not `retry-*`; patch 7 would have told that session nothing.
4. **A re-plan that did not land counts as a failed attempt (#129).** The phase stays `validate`, so
   the gate still reads red and the decider moves on. With K=3 that means escalation at once, not two
   more paid sessions on the old plan. This reads objective file state only, so ADR-0023 holds.
5. **The executor commits the re-plan (#131), on the task's branch only.** `_artifact_root` falls back
   to the clone's main checkout when there is no worktree, and a commit on `main` there would stop the
   clone from syncing. This is the executor's first commit of its own. It still never pushes, opens a
   PR, or notifies on success.
6. **The escalation push names the verdict file.** #130 notes that the message gives no cause. A path
   does not put the text itself on ntfy; `_sync_refused` already pushes a local path.

## Assumptions & Risks
All probes ran on 2026-12-31 in throwaway clones of `main` @ `cb061bd`, `claude` 2.1.358.

| Claim | VERIFIED / ASSUMED | Evidence or mitigation |
|-------|--------------------|------------------------|
| #129 is real: with the shipped "`{kebab-case-name}`" rule, a real session writes the re-plan under another name | **VERIFIED** (until now only read from the code) | Appendix C with the old executor: `fix-greeting-text.plan.md` written next to an untouched `foo.plan.md`, left uncommitted, phase still recorded as `plan` |
| `--append-system-prompt` reaches a `claude -p "/<command>"` session and beats the file name in the command's text | **VERIFIED** (1 real session, opus, low effort) | Appendix C with the new executor: only `foo.plan.md`, committed as `docs(plan): re-plan foo`, and it names `hello-7Q4Z`, a string that was only in the saved verdict |
| The text the executor gets from a red `/validate` contains the failing checks | **VERIFIED** | All 3 red sessions of the #88 probe (`~/night-shift/probe88-evidence/drive-{1,2}.log`) returned the result block and a "Failing check" line, under 2.5 KB each |
| `… \| tee` does not hide a crashed session's exit code | **VERIFIED** | `pipefail` is set (`night_shift_run.sh:30`). Test `(B-validate-rc)`: rc 7 propagates and the phase is not recorded; without `pipefail` it fails |
| The size cap is needed | **VERIFIED** | Without it, a 200 KB verdict gives rc 126 and no session: `(B-verdict-big)` |
| The commit takes only the plan, even with other work staged | **VERIFIED** | `(B-replan)`; removing `-- "$3"` from the commit makes it fail |
| The executor can commit under cron | **ASSUMED**, low risk | The clone has `user.name` and `user.email`, no signing and no hooks, and sessions already commit there under cron. If the commit fails, the drive stops with a "task stuck" push and the phase is not recorded |
| Real `/plan` (long prompt, high effort) follows the path as the small probe command did | **ASSUMED** | If it does not, decision 4 turns the miss into an escalation. The new sentence in `plan.md` also removes the contradiction in the command's own text |

**Known limit.** The hand-off covers Night Shift sessions. A person who runs `/implement` by hand after
an escalation is not given the text; the push says where it is.

## Out of scope
- Patches 5 and 8 of #133.
- #128 (a by-hand drive outside the clone).
- The runbooks: `loop_state.sh clear` keeps its meaning, so no operator step changes.

## Patterns to Follow

**One arm per action; the phase is recorded after the session**
```bash
# SOURCE: scripts/night_shift_run.sh:212-218
    run-implement|retry-reimplement)
      dir="$(_artifact_root "$branch")"
      pp="$(_plan_path_in "$dir" "$slug")"
      claude_run "$dir" "/implement ${pp}" "$n"
      bash "$STORE" set-phase "$n" implement
```
`_plan_path_in` is what `/implement` is given. The re-plan uses the same call, so both agree.

**The store owns file names in the state dir**
```bash
# SOURCE: scripts/loop_state.sh:8,59-61
_file() { printf '%s/%s.state' "$STATE_DIR" "$1"; }
  clear)
    rm -f "$(_file "$task")"
```

**Tests: a fake `claude` that logs its arguments, a real git repo and worktree**
```bash
# SOURCE: scripts/night_shift_run.test.sh:389-392
AL="$WORK/args-b7"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b7" ARGS_LOG="$AL" bash "$RUN" dispatch run-plan 61
assert_contains "$(cat "$AL")" "Bash(gh pr merge *)" "(B7) merge denied on the command line"
```

## Files to Change
| File | Action | Purpose |
|------|--------|---------|
| `scripts/loop_state.sh` | UPDATE | `verdict-file <task>` prints the path; `clear` removes that file too |
| `scripts/loop_state.test.sh` | UPDATE | `(o)`: `clear` removes the verdict |
| `scripts/night_shift_run.sh` | UPDATE | Keep the verdict, hand it to retries, pin and check the re-plan path, commit the re-plan |
| `scripts/night_shift_run.test.sh` | UPDATE | New cases below; three small additions to the fake `claude` |
| `.claude/commands/plan.md` | UPDATE | A re-plan overwrites the existing plan file |
| `.claude/commands/implement.md` | UPDATE | A tracked plan with uncommitted changes gets committed |
| `.claude/commands/validate.md` | UPDATE | A session that stays red ends with the failing checks |

## Tasks
Appendices A and B are the tested change. Use them as the reference for each slice rather than
applying everything at once: add the slice's tests, see them fail for the stated reason, add its code,
see them pass. All line numbers are `main` @ `cb061bd`.

### Task 1: the store knows the verdict file
- File: `scripts/loop_state.sh`, `scripts/loop_state.test.sh`
- Implement: `_verdict()` next to `_file()`; `verdict-file` (creates the state dir, prints the path);
  `clear` removes both files; both usage strings.
- Mirror: `scripts/loop_state.sh:8,59-61`
- Validate: `bash scripts/loop_state.test.sh`. Before the code it stops at `(o)` with
  `Unknown subcommand: verdict-file`.

### Task 2: a retry is told what failed (#130)
- File: `scripts/night_shift_run.sh`, `scripts/night_shift_run.test.sh`
- Implement:
  - `claude_run` takes an optional 4th argument and passes it with `--append-system-prompt`.
  - `run-validate` pipes the session's text through `tee` into the verdict file.
  - `_retry_note N` prints nothing while `attempts` is 0, otherwise the retry sentence and the verdict.
  - The `run-implement|retry-reimplement` arm passes that note.
  - The escalation message ends with the verdict's path.
- Tests: the `mkretry` fixture, `FAKE_RC` in the fake `claude`, `(B-verdict)`, `(B-verdict-big)`,
  `(B-validate-rc)`, the new `(B-escalate)` line.
- Validate: `bash scripts/night_shift_run.test.sh`

### Task 3: the re-plan lands where `/implement` reads (#129)
- File: same two
- Implement: split `run-plan|retry-replan` (`:206-211`). The `retry-replan` arm passes the note plus
  the path from `_plan_path_in`, compares the plan's checksum before and after, and returns without
  recording the phase if the file is missing or unchanged.
- Tests: `FAKE_WRITE` in the fake `claude`; `(B-replan)` rewritten, because it dispatched a re-plan that
  wrote nothing, which now counts as lost; `(B-replan-lost)`; `(C-lost)`. The simulated `/plan` now
  appends (`>>`), because a re-plan that rewrites identical text would also count as lost.
- Validate: `bash scripts/night_shift_run.test.sh`

### Task 4: the re-plan is committed (#131)
- File: same two
- Implement: `_commit_replan dir branch plan-path`, called before `set-phase plan`. It does nothing but
  say so when the checkout is not on the task's branch; it skips the commit when the session already
  made one; it commits only the plan's path.
- Tests: the two commit lines of `(B-replan)`, `(B-replan-self)`, the new commit-count line in
  `(C-fail)`.
- Validate: `bash scripts/night_shift_run.test.sh`

### Task 5: the command texts agree
- File: `.claude/commands/plan.md:67`, `.claude/commands/implement.md:81-82`,
  `.claude/commands/validate.md:121-122`
- Implement: one sentence each, as in Appendix A.
- Validate: `bash .claude/validate.sh`

### Task 6: prove the guards can fail
The first five guards below also pass on the old code, so passing says nothing until they have been seen
to fail. For each row,
break a **scratch copy** of the repo, run its `scripts/night_shift_run.test.sh`, and record the result
in the report. The copies are independent, so run them at the same time.

| Break in `night_shift_run.sh` | Must fail | Observed in the prototype |
|---|---|---|
| `set -euo pipefail` → `set -eu` | `(B-validate-rc)` | rc 2: `want '7' got '0'` and the phase recorded |
| `tail -c 20000` → `cat` | `(B-verdict-big)` | rc 2: `want '0' got '126'` |
| drop `-- "$3"` from the commit | `(B-replan)` "nothing else" | rc 1 |
| make the branch check never true | `(C-fail)` "no commit on the clone's own branch" | rc 1: `want '1' got '2'` |
| `-gt 0` → `-ge 0` | `(B-verdict)` "first-attempt … no note" | rc 1 |
| drop the "unchanged" check | `(B-replan-lost)`, `(C-lost)` | rc 3: `/implement` runs again after the lost re-plan |

### Task 7: report
- File: `.agents/reports/night-shift-retry-handoff-report.md`
- Implement: the usual sections, the Task 6 results and the Appendix C results. The Issue comment goes
  on #129 and names #130 and #131.

## Validation
1. **Gate:** `bash .claude/validate.sh` → rc 0.
2. **All suites:** every `scripts/*.test.sh` → rc 0, 16 of 16. They do not share state, so run them in
   parallel (about 10 s in total).
3. **E2E with real sessions:** Appendix C, both runs at the same time. About 20 s and $0.60 in total.
   - Known-bad, the executor at `cb061bd`: two plans in the worktree, one of them uncommitted, no
     re-plan commit, and 0 lines naming the failing check.
   - Known-good, this branch: only `foo.plan.md`, nothing uncommitted, `docs(plan): re-plan foo` on
     top, and at least 1 line naming the failing check.
   - Both must report `rc=0` and a cost. Without a cost no session ran, and the result says nothing.
4. **PR body:** closing keywords count per Issue, so put `Closes #129`, `Closes #130` and `Closes #131`
   on separate lines, and `Refs #133`. Never put close, fix or resolve in front of `#133`, in the body
   or in a commit message. Then:
   `gh pr view --json closingIssuesReferences --jq '[.closingIssuesReferences[].number]|sort'`
   → exactly `[129,130,131]`. (Checked on merged PRs: #132 gives `[88]`, #126 gives `[]`.)
5. **After the merge:** nothing to install. The clone pulls on its next drain pass, and the commands are
   symlinks into the main checkout, which `/clean-worktree` updates.

A full live run of the ladder, as in #88, is not part of this gate: 8 paid sessions and a public
throwaway Issue, for paths that the drive tests and Appendix C already cover.

## Acceptance Criteria
- [ ] #129: the re-plan session is given the path `/implement` reads, and a re-plan that is not there is
      not recorded as one
- [ ] #130: the failing checks of a red `/validate` are in the next `/implement` and `/plan` session,
      including the `/implement` after a re-plan
- [ ] #131: a rewritten plan is committed on the branch by the executor, alone, and never on `main`
- [ ] First attempts are unchanged: no note is passed
- [ ] Every guard in Task 6 was seen to fail
- [ ] All suites and the gate pass; both Appendix C runs give the stated results
- [ ] The PR closes exactly #129, #130 and #131, references #133, and has a `## 變更說明` section
- [ ] Nothing from patches 5 or 8 is included

## Appendix A: code and command texts

~~~~diff
diff --git a/.claude/commands/implement.md b/.claude/commands/implement.md
index 0ac31a1..11bc001 100644
--- a/.claude/commands/implement.md
+++ b/.claude/commands/implement.md
@@ -79,7 +79,8 @@ Phase 3, by `/validate`, and carries it to main via the PR's squash-merge.
    succeeds. The branch copy is now the single canonical source; deviations the implementer
    records into it (Phase 3 step 5) cannot diverge from a stale draft.
 4. **Idempotence guard** (for the "worktree already exists" row): if
-   `.agents/plans/{slug}.plan.md` is already tracked on the branch, skip the copy/commit.
+   `.agents/plans/{slug}.plan.md` is already tracked on the branch, skip the copy, and commit it
+   only if it has uncommitted changes (a re-plan rewrote it).
    If a main-repo draft still lingers, remove it only when identical to the branch copy;
    otherwise surface the difference to the user rather than silently picking one.
 
diff --git a/.claude/commands/plan.md b/.claude/commands/plan.md
index 85f5a8c..9d950d1 100644
--- a/.claude/commands/plan.md
+++ b/.claude/commands/plan.md
@@ -64,7 +64,9 @@ Delegate heavy codebase research to sub-agents so the main context stays in the
 
 ## Phase 4 — Generate
 
-Write the plan to `.agents/plans/{kebab-case-name}.plan.md`:
+Write the plan to `.agents/plans/{kebab-case-name}.plan.md`. If the current feature branch already
+has this Issue's plan, this is a re-plan: overwrite that file, because the next `/implement` is given
+its path. Structure:
 
 ```markdown
 # Plan: {Feature Name}
diff --git a/.claude/commands/validate.md b/.claude/commands/validate.md
index 9be0bbc..e5e201a 100644
--- a/.claude/commands/validate.md
+++ b/.claude/commands/validate.md
@@ -120,6 +120,7 @@ Overall:   PASS / FAIL
   review → merge.
 - **FAIL**: list every failing check with its error. Fix, re-run, achieve PASS before
   declaring done. Leave the plan in `.agents/plans/` — a failing gate is not "completed".
+  If it stays red, end with that list: the Night Shift hands this session's text to the retry.
 
 ## Phase 5 — Push, open PR, and hand to human review
 
diff --git a/scripts/loop_state.sh b/scripts/loop_state.sh
index 3282364..83d47ac 100755
--- a/scripts/loop_state.sh
+++ b/scripts/loop_state.sh
@@ -1,11 +1,13 @@
 #!/usr/bin/env bash
 # loop_state.sh — durable per-task loop state (phase + attempts + escalated).
 # State dir: ${NIGHT_SHIFT_STATE_DIR:-.night-shift}/<task>.state (key=value lines)
+#            and <task>.verdict (the text of the task's last /validate session)
 set -euo pipefail
 
 STATE_DIR="${NIGHT_SHIFT_STATE_DIR:-.night-shift}"
 
 _file() { printf '%s/%s.state' "$STATE_DIR" "$1"; }
+_verdict() { printf '%s/%s.verdict' "$STATE_DIR" "$1"; }
 
 _read_key() {
   local file="$1" key="$2"
@@ -25,7 +27,7 @@ cmd="${1:-}"
 task="${2:-}"
 
 if [ -z "$cmd" ] || [ -z "$task" ] && [ "$cmd" != "--help" ]; then
-  printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|clear> <task> [phase]\n' "$(basename "$0")" >&2
+  printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|verdict-file|clear> <task> [phase]\n' "$(basename "$0")" >&2
   exit 2
 fi
 
@@ -56,8 +58,12 @@ case "$cmd" in
   set-escalated)
     _write "$(_file "$task")" escalated 1
     ;;
+  verdict-file)
+    mkdir -p "$STATE_DIR"
+    printf '%s\n' "$(_verdict "$task")"
+    ;;
   clear)
-    rm -f "$(_file "$task")"
+    rm -f "$(_file "$task")" "$(_verdict "$task")"
     ;;
   incr-attempts)
     raw=$(_read_key "$(_file "$task")" attempts)
@@ -71,7 +77,7 @@ case "$cmd" in
     ;;
   *)
     printf 'Unknown subcommand: %s\n' "$cmd" >&2
-    printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|clear> <task> [phase]\n' "$(basename "$0")" >&2
+    printf 'Usage: %s <get-phase|get-attempts|get-escalated|set-phase|set-escalated|incr-attempts|verdict-file|clear> <task> [phase]\n' "$(basename "$0")" >&2
     exit 2
     ;;
 esac
diff --git a/scripts/night_shift_run.sh b/scripts/night_shift_run.sh
index e9100c9..9c99d4f 100755
--- a/scripts/night_shift_run.sh
+++ b/scripts/night_shift_run.sh
@@ -165,12 +165,13 @@ check_claude() {  # what the script will exec, whether it clears the floor, and
 # Blocking. The return of each phase IS the phase-complete event. Each phase runs
 # in a fresh `claude -p` session (stdin /dev/null avoids the interactive wait).
 # The executor adds NO push/PR/notify of its own — /validate Phase 5 owns those.
-claude_run() {  # dir cmd N
+claude_run() {  # dir cmd N [note for the session]
   _claude_path_ver >/dev/null
   local out rc=0 t0=$SECONDS
   # The PR is the human gate, so deny the usual merge command. Not a full boundary: `gh -R … pr
   # merge` and `gh api` still get through.
   local args=(-p "$2" --output-format json --disallowedTools "Bash(gh pr merge *)")
+  [ -n "${4:-}" ] && args+=(--append-system-prompt "$4")
   out="$(cd "$1" && "$CLAUDE" "${args[@]}" < /dev/null)" || rc=$?
   jq -r '.earlier_results[]?, .result // empty' <<< "$out" 2>/dev/null || printf '%s\n' "$out"
   _log_usage "$3" "${2%% *}" "$rc" "$((SECONDS - t0))" "$out"
@@ -198,29 +199,67 @@ _plan_path_in() {  # dir slug
   fi
 }
 
+# A retry is a fresh session running the same command, and a red /validate leaves nothing in the
+# worktree. So hand it that session's text. Capped: one argument may not exceed 128 KiB.
+_retry_note() {  # N → the note, or "" on a first attempt
+  [ "$(bash "$STORE" get-attempts "$1")" -gt 0 ] || return 0
+  printf '%s\n\n' "This is a Night Shift retry: an earlier /validate on this branch left the gate red, so the work is not finished even where the plan or the report says it is. Work from what that session reported:"
+  tail -c 20000 "$(bash "$STORE" verdict-file "$1")" 2>/dev/null || true
+}
+
+_sum() { cksum < "$1" 2>/dev/null || true; }  # file → checksum ("" if missing)
+
+# /implement does not commit a plan that is already tracked, so a rewritten one is committed here.
+# Only on the task's own branch: without a worktree, `dir` is the clone's main checkout.
+_commit_replan() {  # dir branch plan-path
+  if [ "$(git -C "$1" branch --show-current 2>/dev/null)" != "$2" ]; then
+    echo "re-plan: $1 is not on $2 — $3 left uncommitted" >&2
+    return 0
+  fi
+  git -C "$1" add -- "$3"
+  git -C "$1" diff --cached --quiet -- "$3" \
+    || git -C "$1" commit -q -m "docs(plan): re-plan $(basename "$3" .plan.md)" -- "$3"
+}
+
 dispatch() {  # decision N
-  local decision="$1" n="$2" slug branch dir pp
+  local decision="$1" n="$2" slug branch dir pp before after
   slug="$(resolve_slug "$n")"
   branch=""; [ -n "$slug" ] && branch="feat/${n}-${slug}"
   case "$decision" in
-    run-plan|retry-replan)
-      # run-plan: clone root (no worktree yet); retry-replan: worktree (retries happen there).
+    run-plan)
+      claude_run "$(_artifact_root "$branch")" "/plan ${n}" "$n"
+      bash "$STORE" set-phase "$n" plan
+      ;;
+    retry-replan)
+      # In the worktree, onto the file the next /implement is given.
       dir="$(_artifact_root "$branch")"
-      claude_run "$dir" "/plan ${n}" "$n"
+      pp="$(_plan_path_in "$dir" "$slug")"
+      before="$(_sum "$pp")"
+      claude_run "$dir" "/plan ${n}" "$n" "$(_retry_note "$n")
+
+Write the new plan to this same file, because the next /implement is given its path: $pp"
+      after="$(_sum "$pp")"
+      # No new plan there → leave the phase at `validate`: the gate still reads red, so the decider
+      # counts a failed attempt instead of paying for another /implement of the old plan.
+      if [ -z "$after" ] || [ "$after" = "$before" ]; then
+        echo "re-plan: #$n wrote no new plan to $pp — counted as a failed attempt" >&2
+        return 0
+      fi
+      _commit_replan "$dir" "$branch" "$pp"
       bash "$STORE" set-phase "$n" plan
       ;;
     run-implement|retry-reimplement)
       # run-implement: ROOT before worktree exists; retry-reimplement: worktree.
       dir="$(_artifact_root "$branch")"
       pp="$(_plan_path_in "$dir" "$slug")"
-      claude_run "$dir" "/implement ${pp}" "$n"
+      claude_run "$dir" "/implement ${pp}" "$n" "$(_retry_note "$n")"
       bash "$STORE" set-phase "$n" implement
       ;;
     run-validate)
       # The worktree once it exists (same root gather_snapshot reads), else the clone.
       dir="$(_artifact_root "$branch")"
       pp="$(_plan_path_in "$dir" "$slug")"
-      claude_run "$dir" "/validate ${pp}" "$n"
+      claude_run "$dir" "/validate ${pp}" "$n" | tee "$(bash "$STORE" verdict-file "$n")"
       bash "$STORE" set-phase "$n" validate
       ;;
     open-pr)
@@ -234,7 +273,7 @@ dispatch() {  # decision N
       local phase attempts
       phase="$(bash "$STORE" get-phase "$n")"
       attempts="$(bash "$STORE" get-attempts "$n")"
-      "$NOTIFY" fail "Night Shift escalation" "#${n}: ${phase} gate red after ${attempts} attempts — needs human triage" || true
+      "$NOTIFY" fail "Night Shift escalation" "#${n}: ${phase} gate red after ${attempts} attempts — needs human triage; last verdict: $(bash "$STORE" verdict-file "$n")" || true
       bash "$STORE" set-escalated "$n"
       ;;
     noop)
~~~~

## Appendix B: tests

~~~~diff
diff --git a/scripts/loop_state.test.sh b/scripts/loop_state.test.sh
index 9bc07df..452f5f8 100755
--- a/scripts/loop_state.test.sh
+++ b/scripts/loop_state.test.sh
@@ -118,7 +118,10 @@ assert_eq "$got" "0" "(n) no escalated key → default 0"
 
 # (o) clear removes the state file: write a phase, clear, get-phase empty + file gone
 bash "$STORE" set-phase task-o plan
+echo FAIL > "$(bash "$STORE" verdict-file task-o)"
 bash "$STORE" clear task-o
+[ -e "$NIGHT_SHIFT_STATE_DIR/task-o.verdict" ] && exists=yes || exists=no
+assert_eq "$exists" "no" "(o) clear removes the kept /validate verdict"
 got=$(bash "$STORE" get-phase task-o)
 assert_eq "$got" "" "(o) clear → get-phase empty"
 [ -e "$NIGHT_SHIFT_STATE_DIR/task-o.state" ] && exists=yes || exists=no
diff --git a/scripts/night_shift_run.test.sh b/scripts/night_shift_run.test.sh
index 73ef161..5886f58 100755
--- a/scripts/night_shift_run.test.sh
+++ b/scripts/night_shift_run.test.sh
@@ -105,12 +105,15 @@ cmd="$2"
 [ -n "${TIMELINE:-}" ]   && echo "claude cwd=$PWD args=$cmd" >> "$TIMELINE"
 [ -n "${ARGS_LOG:-}" ]   && printf '%s\n' "$@" > "$ARGS_LOG"
 [ -n "${FAKE_JSON:-}" ]  && printf '%s\n' "$FAKE_JSON"
+[ -n "${FAKE_WRITE:-}" ] && printf 'revised plan\n' > "$FAKE_WRITE"
 if [ "${SIM_MODE:-0}" = "1" ]; then
   : "${SIM_N:?}" "${SIM_SLUG:?}" "${SIM_ROOT:?}" "${SIM_STATE:?}"
   case "$cmd" in
     *"/plan "*)
+      # SIM_LOSE_REPLAN=1: a second /plan writes under another name.
+      [ "${SIM_LOSE_REPLAN:-0}" = "1" ] && [ -f "$SIM_ROOT/.agents/plans/$SIM_SLUG.plan.md" ] && SIM_SLUG=renamed
       mkdir -p "$SIM_ROOT/.agents/plans"
-      printf '| Issue | #%s |\n' "$SIM_N" > "$SIM_ROOT/.agents/plans/$SIM_SLUG.plan.md" ;;
+      printf '| Issue | #%s |\n' "$SIM_N" >> "$SIM_ROOT/.agents/plans/$SIM_SLUG.plan.md" ;;
     *"/implement "*)
       mkdir -p "$SIM_ROOT/.agents/reports"
       : > "$SIM_ROOT/.agents/reports/$SIM_SLUG-report.md" ;;
@@ -125,7 +128,7 @@ if [ "${SIM_MODE:-0}" = "1" ]; then
       fi ;;
   esac
 fi
-exit 0
+exit "${FAKE_RC:-0}"
 EOF
 chmod +x "$BIN/claude"
 export NIGHT_SHIFT_CLAUDE="$BIN/claude"
@@ -342,17 +345,80 @@ assert_contains "$log_ri" "cwd=$WT_RI"                                        "(
 assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST_RI" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61)" \
           "implement" "(B-reimpl) retry-reimplement records phase=implement"
 
-# (B-replan) retry-replan → /plan 61 in cwd=worktree; phase=plan.
-R="$(mkrepo)"; git -C "$R" branch feat/61-foo
-WT_RP="$WORK/wt-b-replan"; git -C "$R" worktree add -q "$WT_RP" feat/61-foo
-ST_RP="$WORK/state-b-replan"; CLOG_RP="$WORK/clog-b-replan"; : > "$CLOG_RP"
-NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST_RP" CLAUDE_LOG="$CLOG_RP" \
+# A retry fixture: a worktree on feat/61-foo with a committed plan and one red gate. Sets R WT ST PLAN.
+mkretry() {  # name
+  R="$(mkrepo)"; WT="$WORK/wt-$1"; ST="$WORK/state-$1"; PLAN="$WT/.agents/plans/foo.plan.md"
+  git -C "$R" worktree add -q -b feat/61-foo "$WT"
+  mkdir -p "$WT/.agents/plans"; echo "old plan" > "$PLAN"
+  git -C "$WT" add -A; git -C "$WT" commit -qm "docs(plan): add foo plan"
+  NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
+  NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" incr-attempts 61 >/dev/null
+  echo "E2E: FAIL — check-xyz exits 1" > "$ST/61.verdict"
+}
+phase_of() { NIGHT_SHIFT_STATE_DIR="$1" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61; }
+
+# (B-replan) retry-replan → /plan 61 in the worktree, told the path /implement will read. The new
+# plan is committed on the branch, alone; phase=plan.
+mkretry b-replan; CLOG_RP="$WORK/clog-b-replan"; AL="$WORK/args-b-replan"; : > "$CLOG_RP"
+echo "half-done work" > "$WT/other.txt"; git -C "$WT" add other.txt
+NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" CLAUDE_LOG="$CLOG_RP" ARGS_LOG="$AL" FAKE_WRITE="$PLAN" \
+  bash "$RUN" dispatch retry-replan 61
+assert_contains "$(cat "$CLOG_RP")" "cwd=$WT args=/plan 61" "(B-replan) retry-replan invokes /plan 61 in the worktree"
+assert_contains "$(cat "$AL")" "$PLAN" "(B-replan) the session is given the path /implement will read"
+assert_contains "$(cat "$AL")" "check-xyz exits 1" "(B-replan) the session is given the failing check"
+assert_eq "$(git -C "$WT" show HEAD:.agents/plans/foo.plan.md)" "revised plan" "(B-replan) the new plan is committed"
+assert_eq "$(git -C "$WT" show --format= --name-only HEAD)" ".agents/plans/foo.plan.md" "(B-replan) nothing else is committed with it"
+assert_eq "$(phase_of "$ST")" "plan" "(B-replan) retry-replan records phase=plan"
+
+# (B-replan-lost) the session wrote its plan elsewhere: not recorded, so the gate still reads red.
+mkretry b-lost
+OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_WRITE="$WT/.agents/plans/renamed.plan.md" \
+  bash "$RUN" dispatch retry-replan 61 2>&1)"
+assert_eq "$(phase_of "$ST")" "validate" "(B-replan-lost) a renamed plan is not recorded as a re-plan"
+assert_contains "$OUT" "$PLAN" "(B-replan-lost) names the plan that did not change"
+assert_eq "$(git -C "$WT" rev-list --count HEAD)" "2" "(B-replan-lost) nothing committed"
+
+# (B-replan-self) the session committed the plan itself: no second commit, still recorded.
+mkretry b-self
+cat > "$WORK/committing-claude" << EOF
+#!/usr/bin/env bash
+[ "\$1" = "--version" ] && exec "$BIN/claude" --version
+echo "revised plan" > "$PLAN"; git -C "$WT" commit -qam "own commit"
+EOF
+chmod +x "$WORK/committing-claude"
+NIGHT_SHIFT_CLAUDE="$WORK/committing-claude" NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" \
   bash "$RUN" dispatch retry-replan 61
-log_rp="$(cat "$CLOG_RP")"
-assert_contains "$log_rp" "args=/plan 61"  "(B-replan) retry-replan invokes /plan 61"
-assert_contains "$log_rp" "cwd=$WT_RP"    "(B-replan) retry-replan runs in the worktree"
-assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST_RP" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61)" \
-          "plan" "(B-replan) retry-replan records phase=plan"
+assert_eq "$(git -C "$WT" log -1 --format=%s)" "own commit" "(B-replan-self) no second commit"
+assert_eq "$(phase_of "$ST")" "plan" "(B-replan-self) recorded as a re-plan"
+
+# (B-verdict) /validate's text is kept for the retry, and only a retry is given it.
+mkretry b-verdict; AL="$WORK/args-b-verdict"
+NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_JSON='{"result":"E2E: FAIL — check-abc exits 7"}' \
+  bash "$RUN" dispatch run-validate 61 >/dev/null
+for d in retry-reimplement run-implement; do   # run-implement is what follows a re-plan
+  NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" ARGS_LOG="$AL" bash "$RUN" dispatch "$d" 61
+  assert_contains "$(cat "$AL")" "check-abc exits 7" "(B-verdict) $d is given the failing check"
+done
+assert_not_contains "$(cat "$AL")" "check-xyz" "(B-verdict) only the latest verdict is handed over"
+for d in run-plan run-implement; do
+  NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b-first" ARGS_LOG="$AL" bash "$RUN" dispatch "$d" 61
+  assert_not_contains "$(cat "$AL")" "--append-system-prompt" "(B-verdict) first-attempt $d carries no note"
+done
+
+# (B-verdict-big) a verdict longer than one argv string may be (128 KiB) still starts the session.
+mkretry b-big; AL="$WORK/args-b-big"
+{ head -c 200000 /dev/zero | tr '\0' x; echo; echo "check-last exits 9"; } > "$ST/61.verdict"
+RC=0; NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" ARGS_LOG="$AL" \
+  bash "$RUN" dispatch retry-reimplement 61 || RC=$?
+assert_eq "$RC" "0" "(B-verdict-big) the session starts"
+assert_contains "$(tail -c 500 "$AL" 2>/dev/null)" "check-last exits 9" "(B-verdict-big) keeps the end of the text"
+
+# (B-validate-rc) a crashed /validate is not recorded: its rc survives the pipe that keeps the text.
+mkretry b-rc; NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
+RC=0; NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_RC=7 \
+  bash "$RUN" dispatch run-validate 61 >/dev/null || RC=$?
+assert_eq "$RC" "7" "(B-validate-rc) the session's rc propagates"
+assert_eq "$(phase_of "$ST")" "implement" "(B-validate-rc) phase not recorded"
 
 # (B-escalate) escalate → notify(fail, phase+attempts), set-escalated; no claude, no pr.
 R="$(mkrepo)"; git -C "$R" branch feat/61-foo
@@ -372,6 +438,7 @@ nlog_esc2="$(cat "$NLOG_ESC2")"
 assert_contains "$nlog_esc2"  "fail"     "(B-escalate) notify called with level=fail"
 assert_contains "$nlog_esc2"  "validate" "(B-escalate) notify message contains phase"
 assert_contains "$nlog_esc2"  "3"        "(B-escalate) notify message contains attempt count"
+assert_contains "$nlog_esc2"  "$ST_ESC2/61.verdict" "(B-escalate) notify message says where the last verdict is"
 assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST_ESC2" bash "$SCRIPT_DIR/loop_state.sh" get-escalated 61)" \
           "1" "(B-escalate) set-escalated marker written"
 assert_eq "$(cat "$CLOG_ESC2")" "" "(B-escalate) no claude invocation on escalate"
@@ -526,6 +593,8 @@ replan_line="$(awk -v n="$first_val_ln" 'NR>n && /args=\/plan /{ print; exit }'
 assert_contains "$replan_line" "/plan" "(C-fail) retry-replan (/plan) fires during ladder"
 after_replan="$(awk '/args=\/plan /{p++; next} p==2 && /args=\//{print; exit}' "$TL_CF")"
 assert_contains "$after_replan" "/implement" "(C-fail) the new plan is implemented before it is validated"
+# the task has no worktree here, so its plan must not be committed on the clone's own branch
+assert_eq "$(git -C "$R" rev-list --count HEAD)" "1" "(C-fail) no commit on the clone's own branch"
 # second run is a pure no-op: claim → noop (ESCALATED=1) → release; no new notify
 OUT_CF2="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$STATE_CF" \
               FAKE_LABELS="ready-for-agent" SIM_STATE="$ST_CF" \
@@ -534,6 +603,20 @@ OUT_CF2="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$STATE_CF" \
 assert_contains "$OUT_CF2" "done: #61" "(C-fail) second run → done (noop)"
 assert_eq "$(cat "$NLOG_CF" | grep -c 'notify')" "1" "(C-fail) no second notify on re-run"
 
+# (C-lost) a re-plan written under another name costs one attempt and no further session: the old
+# plan is not implemented again, the next step is the escalation.
+R="$(mkrepo)"; git -C "$R" branch feat/61-foo
+ST="$WORK/sim-c-lost"; mkdir -p "$ST"; TL="$WORK/tl-c-lost"; NL="$WORK/nlog-c-lost"; : > "$TL"; : > "$NL"
+RC=0
+NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c-lost" FAKE_LABELS="ready-for-agent" \
+  SIM_STATE="$ST" TIMELINE="$TL" SIM_MODE=1 SIM_FAIL_VALIDATE=1 SIM_LOSE_REPLAN=1 SIM_N=61 SIM_SLUG=foo \
+  SIM_ROOT="$R" NOTIFY_LOG="$NL" NIGHT_SHIFT_NOTIFY="$BIN/notify" \
+  bash "$RUN" run 61 >/dev/null 2>&1 || RC=$?
+assert_eq "$RC" "0" "(C-lost) drive → exit 0"
+assert_eq "$(sed -n 's/.*args=\/\([a-z]*\) .*/\1/p' "$TL" | tr '\n' ' ')" \
+          "plan implement validate implement validate plan " "(C-lost) no session after the lost re-plan"
+assert_eq "$(nlines "$NL")" "1" "(C-lost) one escalation"
+
 # =============================================================================
 # Slice V — spawner version floor: the binary the SCRIPT resolves, not the shell's alias
 # =============================================================================
~~~~

## Appendix C: real-session probe

Not to be committed. Save it as `real-probe.sh` in a scratch directory and give it a name and a
checkout: `bash real-probe.sh old <clone at cb061bd> & bash real-probe.sh new <this worktree> & wait`,
then read `real-old/summary` and `real-new/summary`.

~~~~bash
#!/usr/bin/env bash
# real-probe.sh NAME EXECUTOR_REPO — dispatch retry-replan with a REAL claude session in a throwaway repo.
# `/plan 61` is swapped for a small command whose text is the shipped "{kebab-case-name}" rule, so the
# only thing that can name the path is what the executor passes.
set -u
name="$1"; exe="$2"
W="$(cd "$(dirname "$0")" && pwd)/real-$name"; mkdir "$W" || exit 98
R="$W/repo"; WT="$W/wt"; ST="$W/state"
git init -q -b main "$R"; git -C "$R" config user.email t@t; git -C "$R" config user.name t
mkdir -p "$R/.claude/commands" "$R/scripts"
printf '#!/usr/bin/env bash\necho helo\n' > "$R/scripts/greet.sh"; chmod +x "$R/scripts/greet.sh"
cat > "$R/.claude/commands/probe-plan.md" <<'EOF'
---
description: Write a short implementation plan (no code)
model: opus
effort: low
---
# Plan
**Input**: Issue $ARGUMENTS, "Correct the text that the greeting script prints".

PLAN ONLY, no code. Look at `scripts/`, then write a plan of at most 15 lines to
`.agents/plans/{kebab-case-name}.plan.md`: a summary, the tasks, and how to validate. Name the
failure the plan has to fix, if you know of one. Then report the plan path in one line.
EOF
git -C "$R" add -A; git -C "$R" commit -qm init
git -C "$R" worktree add -q -b feat/61-foo "$WT"
mkdir -p "$WT/.agents/plans"; printf '# Plan: foo\n\n| Issue | #61 |\n\nOld plan.\n' > "$WT/.agents/plans/foo.plan.md"
git -C "$WT" add -A; git -C "$WT" commit -qm "docs(plan): add foo plan"
mkdir -p "$ST"; printf 'phase=validate\nattempts=2\n' > "$ST/61.state"
printf 'Overall: FAIL\n**Failing check:** `scripts/greet.sh` must print `hello-7Q4Z` but prints `helo`.\n' > "$ST/61.verdict"
cat > "$W/claude" <<EOF
#!/usr/bin/env bash
real="$(command -v claude)"
[ "\${1:-}" = "--version" ] && exec "\$real" --version
shift 2                       # drop: -p "/plan 61"
exec timeout 150 "\$real" -p "/probe-plan 61" "\$@"
EOF
chmod +x "$W/claude"
rc=0
env -i PATH="$PATH" HOME="$HOME" NIGHT_SHIFT_CLAUDE="$W/claude" NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" \
  bash "$exe/scripts/night_shift_run.sh" dispatch retry-replan 61 > "$W/out.log" 2>&1 || rc=$?
{
  echo "=== $name: rc=$rc phase=$(sed -n 's/^phase=//p' "$ST/61.state")"
  echo "plans in worktree: $(ls "$WT/.agents/plans" | tr '\n' ' ')"
  echo "uncommitted: $(git -C "$WT" status --porcelain | tr '\n' ' ')"
  echo "log: $(git -C "$WT" log --format=%s | tr '\n' '|')"
  echo "plan at HEAD names the failing check: $(git -C "$WT" show HEAD:.agents/plans/foo.plan.md | grep -c 7Q4Z)"
  echo "cost: $(jq -r .cost_usd "$ST/usage.jsonl") seconds: $(jq -r .seconds "$ST/usage.jsonl")"
  echo "--- session text"; cat "$W/out.log"
} > "$W/summary"
~~~~

Observed while planning:

~~~~text
=== old: rc=0 phase=plan
plans in worktree: fix-greeting-text.plan.md foo.plan.md 
uncommitted: ?? .agents/plans/fix-greeting-text.plan.md 
log: docs(plan): add foo plan|init|
plan at HEAD names the failing check: 0
cost: 0.2984658 seconds: 18
=== new: rc=0 phase=plan
plans in worktree: foo.plan.md 
uncommitted: 
log: docs(plan): re-plan foo|docs(plan): add foo plan|init|
plan at HEAD names the failing check: 3
cost: 0.2982152 seconds: 13
~~~~
