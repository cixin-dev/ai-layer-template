# Implement Report: replace pipe-into-`grep -q` under `pipefail` to prevent SIGPIPE false misses

**Plan**: `.agents/plans/grep-q-pipefail-sigpipe.plan.md`
**Issue**: #141
**Branch**: `feat/141-grep-q-pipefail-sigpipe`

## Tasks completed

| Task | Status | Result |
|------|--------|--------|
| 1. Add deterministic failing regression tests | ✅ | Known-bad verified on unfixed code: `piv_check.test.sh` test(o) failed with rc 1 (`first commit on branch does not add a plan file`); `harness_freshness.test.sh` test(16b) failed with rc 0 instead of rc 1 (`fresh`, missed unreachable skill) |
| 2. Fix production scripts | ✅ | Replaced `| grep -q` with here-string (`<<<`) in `scripts/piv_check.sh`, `.claude/hooks/harness_freshness.sh`, `scripts/loop_state.sh`, `scripts/night_shift_run.sh` |
| 3. Fix test scripts | ✅ | Replaced all `| grep -q*` in all 9 `scripts/*.test.sh` files with here-string (`<<<`) |
| 4. Verify zero remaining pattern + full test suite | ✅ | Zero remaining `\|[[:space:]]*grep\b.*-q` in `scripts/` and `.claude/`; all 16 `scripts/*.test.sh` passed (rc 0) |

## Validation results

| Check | Result |
|-------|--------|
| Known-bad `bash scripts/piv_check.test.sh` (unfixed `piv_check.sh`) | rc 2, only `test(o)` fails (`rc=1`, false missing plan file) |
| Known-bad `bash scripts/harness_freshness.test.sh` (unfixed `harness_freshness.sh`) | rc 2, only `test(16b)` fails (`rc 0, want 1`, missed unreachable skill) |
| `grep -rn -E '\|[[:space:]]*grep\b.*-q' --include='*.sh' scripts/ .claude/` | rc 1 (zero matches) |
| All 16 `scripts/*.test.sh` | rc 0 each (`All tests passed.`) |
| `bash .claude/validate.sh` | rc 0 (`exec_bit_check.sh`, `command_args_check.sh`, `piv_check.sh` all passed) |

## Files changed

| File | Change |
|------|--------|
| `scripts/piv_check.sh` | Replaced `printf '%s\n' "$added_files" \| grep -qE` with `<<< "$added_files"` and updated comment |
| `.claude/hooks/harness_freshness.sh` | Captured `awk` frontmatter into `local fm` and matched with `<<< "$fm"` |
| `scripts/loop_state.sh` | Replaced both `printf '%s' "$raw" \| grep -qE` checks with `<<< "$raw"` |
| `scripts/night_shift_run.sh` | Replaced `printf '%s' "$cmd" \| grep -qE` check with `<<< "$cmd"` |
| `scripts/piv_check.test.sh` | Replaced all `\| grep -q*` with `<<<`; added `test(o)` (>64 KB multi-file first commit SIGPIPE regression) |
| `scripts/harness_freshness.test.sh` | Replaced `\| grep -qF` with `<<<`; added `test(16b)` (>64 KB frontmatter SIGPIPE regression) |
| `scripts/validate_gate.test.sh` | Replaced `\| grep -qF` in `assert_contains` / `assert_not_contains` with `<<<` |
| `scripts/notify.test.sh` | Replaced `\| grep -qF` in `assert_contains` with `<<<` |
| `scripts/exec_bit_check.test.sh` | Replaced 3 inline `\| grep -q` checks with `<<<` |
| `scripts/sync.test.sh` | Replaced `\| grep -qF` in `assert_contains` / `assert_not_contains` with `<<<` |
| `scripts/unsync.test.sh` | Replaced `\| grep -qF` in `assert_contains` / `assert_not_contains` with `<<<` |
| `scripts/night_shift_loop.test.sh` | Replaced `\| grep -qF` in `assert_contains` / `assert_not_contains` with `<<<` |
| `scripts/night_shift_run.test.sh` | Replaced `\| grep -qF` in `assert_contains` / `assert_not_contains` with `<<<` |

## Tests written

- **`scripts/piv_check.test.sh` `test(o)`**: first commit adds `.agents/plans/my-feature.plan.md` plus 500 long paths (>130 KB) under `.agents/scratch_...`, deterministically overflowing the 64 KB pipe buffer on the old pipe code and passing with the here-string fix.
- **`scripts/harness_freshness.test.sh` `test(16b)`**: user-invoked `SKILL.md` with `disable-model-invocation: true` followed by 1,200 extra frontmatter lines (>90 KB), deterministically overflowing the pipe buffer on the old `awk | grep -qE` and passing with captured `fm` + here-string.

## Deviations from plan

None.
