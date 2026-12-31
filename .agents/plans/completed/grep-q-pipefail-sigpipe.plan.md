# Plan: Replace pipe-into-`grep -q` under `pipefail` to prevent SIGPIPE false misses

## Summary
Under `set -o pipefail`, piping text into `grep -q` can turn a real match into a false miss: `grep -q` exits
immediately on the first matching line, so if the upstream writer (`printf` or `awk`) still has bytes left to
write, it dies of SIGPIPE (rc 141) and `pipefail` reports "no match". PR #140 fixed `_terminal_for` in
`scripts/night_shift_loop.sh`; this change replaces all remaining `| grep -q` sites in `scripts/` and
`.claude/` with here-string matching (`grep -q... <<< "$var"`), and adds deterministic regression tests for
`scripts/piv_check.sh` and `.claude/hooks/harness_freshness.sh` that fail every time on the old pipe code
and pass every time with the fix.

## Metadata
| Field | Value |
|-------|-------|
| Type | BUG_FIX |
| Complexity | LOW |
| Systems affected | `scripts/piv_check.sh`, `.claude/hooks/harness_freshness.sh`, `scripts/loop_state.sh`, `scripts/night_shift_run.sh`, `scripts/*.test.sh` |
| Issue | #141 |

Branch: `feat/141-grep-q-pipefail-sigpipe`.

## Decisions
1. **Here-string (`<<<`) everywhere under `pipefail`.** Matches the pattern already used in
   `scripts/night_shift_run.sh:70`, `scripts/command_args_check.test.sh:25`, and `scripts/night_shift_loop.sh:71`.
   Converting the 3 single-line sites (`scripts/loop_state.sh:40,71`, `scripts/night_shift_run.sh:430`) as well
   eliminates the entire `| grep -q` class across `scripts/` and `.claude/`.
2. **Capture `awk` output before matching in `_user_invoked`.** In `.claude/hooks/harness_freshness.sh:184-185`,
   capture the extracted frontmatter into a local variable `fm` and run `grep -qE ... <<< "$fm"`.
3. **Deterministic, zero-sleep regression tests using pipe-buffer overflow (>64 KB).**
   - In `scripts/piv_check.test.sh`: a first commit that adds `.agents/plans/my-feature.plan.md` plus enough
     extra paths so `added_files` exceeds the 64 KB pipe buffer. Because `.agents/...` sorts first, the old
     `printf ... | grep -qE` deterministically triggers SIGPIPE and fails; the here-string passes every time.
   - In `scripts/harness_freshness.test.sh`: a user-invoked `SKILL.md` with `disable-model-invocation: true`
     at the top of its frontmatter followed by >64 KB of extra frontmatter lines before the closing `---`.
     The old `awk ... | grep -qE` deterministically triggers SIGPIPE and misses the finding (rc 0); the fix
     catches it (rc 1) every time.
4. **Preserve `--` before pattern arguments where already present** (and add `--` when safe, e.g. fixed-string
   `grep -qF -- "$pattern" <<< "$output"` so patterns starting with `-` are never parsed as flags).

## Files to Change

**Production scripts**
- `scripts/piv_check.sh:65-67` — replace `printf '%s\n' "$added_files" | grep -qE ...` with `<<< "$added_files"`, update comment
- `.claude/hooks/harness_freshness.sh:182-186` — capture `awk` frontmatter into `local fm` and match with `<<< "$fm"`
- `scripts/loop_state.sh:40,71` — replace `printf '%s' "$raw" | grep -qE '^[0-9]+$'` with `<<< "$raw"`
- `scripts/night_shift_run.sh:430` — replace `printf '%s' "$cmd" | grep -qE '^[0-9]+$'` with `<<< "$cmd"`

**Test scripts**
- `scripts/piv_check.test.sh` — replace all `| grep -q*` with `<<<`; add deterministic multi-line SIGPIPE regression test
- `scripts/harness_freshness.test.sh` — replace `| grep -qF` with `<<<`; add deterministic multi-line frontmatter SIGPIPE regression test
- `scripts/validate_gate.test.sh:17,25` — replace `| grep -qF` with `<<<`
- `scripts/notify.test.sh:40` — replace `| grep -qF` with `<<<`
- `scripts/exec_bit_check.test.sh:35,52,55` — replace `| grep -q` with `<<<`
- `scripts/sync.test.sh:17,25` — replace `| grep -qF` with `<<<`
- `scripts/unsync.test.sh:18,26` — replace `| grep -qF` with `<<<`
- `scripts/night_shift_loop.test.sh:25,32` — replace `| grep -qF` with `<<<`
- `scripts/night_shift_run.test.sh:27,34` — replace `| grep -qF` with `<<<`

## Ordered Task List
1. **Add deterministic failing regression tests** to `scripts/piv_check.test.sh` and
   `scripts/harness_freshness.test.sh`, and verify both FAIL on the current code for the right reason
   (known-bad check).
2. **Fix production scripts** (`scripts/piv_check.sh`, `.claude/hooks/harness_freshness.sh`,
   `scripts/loop_state.sh`, `scripts/night_shift_run.sh`) and verify the new regression tests flip to PASS.
3. **Replace remaining `| grep -q` in test helpers/assertions** across all 9 `scripts/*.test.sh` files.
4. **Verify zero remaining `| grep -q`** across `scripts/` and `.claude/`, run all `scripts/*.test.sh` and
   `bash .claude/validate.sh`.

## Validation
1. **Zero remaining pattern check**:
   `grep -rn -E '\|[[:space:]]*grep\b.*-q' scripts/ .claude/` returns no matches (rc 1).
2. **Known-bad → known-good verification**:
   - New multi-line case in `scripts/piv_check.test.sh` fails against `main`'s `scripts/piv_check.sh` and
     passes against the fixed script.
   - New multi-line frontmatter case in `scripts/harness_freshness.test.sh` fails against `main`'s
     `.claude/hooks/harness_freshness.sh` (rc 0 instead of rc 1) and passes against the fixed script (rc 1).
3. **Full test suite**: every `scripts/*.test.sh` exits 0.
4. **Mechanical gate**: `bash .claude/validate.sh` exits 0 (checks exec bits, command args, PIV invariants).
