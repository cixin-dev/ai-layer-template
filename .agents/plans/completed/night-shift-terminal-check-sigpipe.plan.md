# Plan: Night Shift — a finished Issue is never selected, however slowly `snapshot` writes

## Summary
`_terminal_for` pipes the executor's `snapshot` into `grep -q`, which quits at the first match. If `snapshot`
still has lines to write, it dies of SIGPIPE, and `pipefail` turns the match into "not terminal", so
`select_issue` offers a finished Issue again. The fix reads the whole snapshot first and matches it from a
here-string. A new test, (S3c), makes the fake executor write its second line late, so it fails on the old
line every time. The complete change was built and tested in a throwaway clone of `main` @ `d1b181a`, and
Appendix A is that diff.

## User Story
As a Night Shift operator I want a finished Issue never to be selected again, so that the log shows no empty
dispatch and a red `night_shift_loop.test.sh` always means a real defect.

## Metadata
| Field | Value |
|-------|-------|
| Type | BUG_FIX |
| Complexity | LOW |
| Systems affected | Night Shift loop (`select`), its test |
| Issue | #139 |

Branch: `feat/139-night-shift-terminal-check-sigpipe`.

## Decisions
1. **Here-string, as tested in the Issue.** The file already matches this way (`night_shift_loop.sh:159`), and
   so does the executor (`night_shift_run.sh:70`).
2. **The lag is a switch on the existing fake executor (`FAKE_SNAPSHOT_LAG`)**, like its other `FAKE_*`
   switches. Unset, no `sleep` is started.
3. **0.5 s of lag.** (S3c) checks two Issues, so it adds 1 s to the suite. The lag only has to outlast `grep`
   quitting. On a very slow machine the test could miss the old defect, but it can never fail on correct
   code, because the fixed line does not depend on timing.
4. **A `snapshot` that fails is still "not terminal", as today**, unless it had already written the match.
   The Issue does not ask to change this.

## Assumptions & Risks
Probed on 2027-01-01 with bash 5.2.21 on 8 cores, in a throwaway clone. "Old" is `main`'s line, "new" the fix.

| Claim | VERIFIED / ASSUMED | Evidence |
|-------|--------------------|----------|
| (S3c) fails on the old line every time | **VERIFIED** | New test with the old loop: 34 of 34 suite runs gave rc 1 (10 one by one, 24 at 8 in parallel). (S3c) was the only failure each time: `want '63' got '62'` |
| The suite passes with the fix, also under load | **VERIFIED** | 34 of 34 runs gave rc 0, in the same mix |
| It works with the real executor | **VERIFIED** | Real loop and `night_shift_run.sh`, fake `gh`, #62 with an open PR, `sleep 0.2` after the `PR_OPEN` line of `gather_snapshot`: old picked 62 in 20 of 20, new picked 63 in 20 of 20, all rc 0 |
| The miss is rare without added lag | **VERIFIED** | Same setup, no `sleep`: both picked 63 in 200 of 200. The Issue saw 1 miss in 600. So a plain repeat run proves nothing; use (S3c) |
| No other suite is affected | **VERIFIED** | All 16 `scripts/*.test.sh` gave rc 0 on the fixed tree |
| The other `grep -q` pipes in `night_shift_run.sh` and `loop_state.sh` are safe | **VERIFIED** for one-line input | One-line `printf '%s' … \| grep -q`: 0 misses in 12,000 under load. Input with several lines is not safe, see "Out of scope" |

## Out of scope
The Issue limits the change to this one line. Found while checking its scope, and worth its own Issue:

- **`printf '%s' "$text" | grep -q` can also miss when `$text` has several lines.** Under load it missed 10 of
  12,000 matches on a six-line text; the here-string missed 0. All these scripts set `pipefail`.
- The places that read such text: `piv_check.sh:67`, `.claude/hooks/harness_freshness.sh:184-185` (`awk` into
  `grep -q`), and the `assert_contains` / `assert_not_contains` helpers of most `scripts/*.test.sh`, including
  `night_shift_loop.test.sh:24-36`.
- So a rare false `FAIL … (missing '…')` from `assert_contains` stays possible after this change. It is not
  the defect fixed here, which showed as `want '63' got '62'`. If one appears, run the suite again and say so
  in the report. Do not widen this change.

## Patterns to Follow

**Match captured text from a here-string**
```bash
# SOURCE: scripts/night_shift_run.sh:67-71
_has_label() {  # N label → exit 0 if present
  local labels
  labels="$(_gh_read issue view "$1" --json labels --jq '.labels[].name')" || exit 6
  grep -Fxq -- "$2" <<< "$labels"
}
```

**A `select` test: fake `gh` and executor, one marker file, one assertion**
```bash
# SOURCE: scripts/night_shift_loop.test.sh:197-202
: > "$RS3a/pr-open-62"   # 62 is terminal (PR open)
got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
       RUN_STATE="$RS3a" NIGHT_SHIFT_STATE_DIR="$ST3a" \
       FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
       bash "$LOOP" select 2>&1)"
assert_eq "$got" "63" "(S3a) PR_OPEN=1 issue excluded; next candidate selected"
```

## Files to Change
| File | Action | Purpose |
|------|--------|---------|
| `scripts/night_shift_loop.test.sh` | UPDATE | `FAKE_SNAPSHOT_LAG` in the fake executor, and (S3c) |
| `scripts/night_shift_loop.sh` | UPDATE | `_terminal_for` reads the whole snapshot before matching |

## Tasks

### Task 1: The failing test
- File: `scripts/night_shift_loop.test.sh`
- Action: UPDATE
- Implement: the test part of Appendix A. The fake `snapshot` writes its two lines separately, with an
  optional `sleep` between them. (S3c) goes after (S3b) and reuses (S3a)'s state, where #62 has an open PR.
- Mirror: `scripts/night_shift_loop.test.sh:197-202`
- Validate: `bash scripts/night_shift_loop.test.sh; echo "rc=$?"` → rc 1, with
  `FAIL: (S3c) … (want '63' got '62')` as the only `FAIL`.

### Task 2: The fix
- File: `scripts/night_shift_loop.sh`
- Action: UPDATE
- Implement: the loop part of Appendix A. Nothing else in the file changes.
- Mirror: `scripts/night_shift_run.sh:67-71`
- Validate: the same command → `All tests passed.`, rc 0.

## Validation
```bash
bash .claude/validate.sh                       # the gate
# every suite, 6 at a time (about 25 s) → 16 lines, all rc=0
( for t in scripts/*.test.sh; do
    while [ "$(jobs -rp | wc -l)" -ge 6 ]; do wait -n; done
    { bash "$t" >/dev/null 2>&1; echo "rc=$? $t"; } &
  done; wait )
```

End-to-end checks for `/validate`:
- [ ] **Known-good:** `bash scripts/night_shift_loop.test.sh` on the branch → `All tests passed.`, rc 0.
- [ ] **Known-bad:** the same test beside `main`'s loop → rc 1, only (S3c) fails, with `want '63' got '62'`:
  ```bash
  d="$(mktemp -d)"; cp scripts/*.sh "$d/"; git show main:scripts/night_shift_loop.sh > "$d/night_shift_loop.sh"
  bash "$d/night_shift_loop.test.sh"; echo "rc=$?"
  ```
  This works until the PR is merged. After that, use `d1b181a` instead of `main`.
- [ ] `git diff main --stat -- scripts` lists only the two files above.

## Acceptance Criteria
- [ ] All tasks completed
- [ ] A finished Issue is not selected, however slowly `snapshot` writes ((S3c))
- [ ] (S3c) was seen to fail on the old line before the fix went in
- [ ] Checks pass with zero errors
- [ ] Only the two files change, besides the plan and the report

## Appendix A — the tested change
Apply with `git apply`, or by hand, test part first (Task 1).

```diff
diff --git a/scripts/night_shift_loop.sh b/scripts/night_shift_loop.sh
index 7f084a0..9d9891f 100755
--- a/scripts/night_shift_loop.sh
+++ b/scripts/night_shift_loop.sh
@@ -67,7 +67,8 @@ _candidates_tsv() {
 }
 
 _terminal_for() {  # N → exit 0 if already terminal (PR open or escalated)
-  "$RUN" snapshot "$1" 2>/dev/null | grep -qE '^(PR_OPEN|ESCALATED)=1$'
+  # Not a pipe: `grep -q` quits at the match, and `pipefail` would report the SIGPIPE as "no match".
+  grep -qE '^(PR_OPEN|ESCALATED)=1$' <<< "$("$RUN" snapshot "$1" 2>/dev/null)"
 }
 
 # select_issue [exclude_csv] — lowest grabbable Issue not present in the optional
diff --git a/scripts/night_shift_loop.test.sh b/scripts/night_shift_loop.test.sh
index adbd153..49d89a0 100755
--- a/scripts/night_shift_loop.test.sh
+++ b/scripts/night_shift_loop.test.sh
@@ -95,6 +95,7 @@ chmod +x "$BIN/gh"
 # Responds to `snapshot <N>`: emits PR_OPEN and ESCALATED from marker files.
 # On `run <N>` (or bare `<N>`): marks the issue terminal and logs to TIMELINE.
 # FAKE_RUN_FAIL_N — if set, returns exit FAKE_RUN_RC (default 4) for that issue number.
+# FAKE_SNAPSHOT_LAG — if set, `snapshot` writes its second line that many seconds late.
 # FAKE_SPAWNER_BAD — if 1, `check-claude` refuses with rc 5.
 cat > "$BIN/run" << 'RUNEOF'
 #!/usr/bin/env bash
@@ -106,7 +107,9 @@ case "$cmd" in
     pr=0; esc=0
     [ -f "${RUN_STATE:-}/pr-open-$n"  ] && pr=1
     [ -f "${RUN_STATE:-}/escalated-$n" ] && esc=1
-    printf 'PR_OPEN=%s\nESCALATED=%s\n' "$pr" "$esc"
+    printf 'PR_OPEN=%s\n' "$pr"
+    [ -n "${FAKE_SNAPSHOT_LAG:-}" ] && sleep "$FAKE_SNAPSHOT_LAG"
+    printf 'ESCALATED=%s\n' "$esc"
     ;;
   check-claude)
     [ "${FAKE_SPAWNER_BAD:-0}" = "1" ] && exit 5
@@ -211,6 +214,14 @@ got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
        bash "$LOOP" select 2>&1)"
 assert_eq "$got" "63" "(S3b) ESCALATED=1 issue excluded; next candidate selected"
 
+# (S3c) the match does not depend on how fast `snapshot` writes: its second line comes after the
+# matching one, late enough that a reader which quits at the match is gone (#139).
+got="$(NIGHT_SHIFT_GH="$BIN/gh" NIGHT_SHIFT_RUN="$BIN/run" \
+       RUN_STATE="$RS3a" NIGHT_SHIFT_STATE_DIR="$ST3a" FAKE_SNAPSHOT_LAG=0.5 \
+       FAKE_GH_TSV="$(printf '62\tready-for-agent\n63\tready-for-agent')" \
+       bash "$LOOP" select 2>&1)"
+assert_eq "$got" "63" "(S3c) PR_OPEN=1 issue excluded when snapshot is still writing"
+
 # (S4) empty ready set → empty output.
 ST4="$WORK/state-s4"; mkdir -p "$ST4"
 RS4="$WORK/run-s4"; mkdir -p "$RS4"
```
