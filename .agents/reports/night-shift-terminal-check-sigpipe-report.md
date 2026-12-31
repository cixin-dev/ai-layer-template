# Implement Report: a finished Issue is never selected, however slowly `snapshot` writes

**Plan**: `.agents/plans/night-shift-terminal-check-sigpipe.plan.md`
**Issue**: #139
**Branch**: `feat/139-night-shift-terminal-check-sigpipe`

## Tasks completed

| Task | Status | Result |
|------|--------|--------|
| 1. The failing test | ✅ | With the old loop, `night_shift_loop.test.sh` gave rc 1. (S3c) was the only failure: `want '63' got '62'` |
| 2. The fix | ✅ | `All tests passed.`, rc 0 |

## Validation results

| Check | Result |
|-------|--------|
| `bash scripts/night_shift_loop.test.sh` (known-good) | `All tests passed.`, rc 0 |
| The same test beside `main`'s loop (known-bad) | rc 1, only (S3c) fails, `want '63' got '62'` |
| All 16 `scripts/*.test.sh`, 6 at a time | rc 0 each |
| `bash .claude/validate.sh` | rc 0 |

Each was run once here. The repeated and under-load runs (34 of 34 each way) are the Plan phase's, recorded in
the plan; they were not repeated.

## Files changed

| File | Change |
|------|--------|
| `scripts/night_shift_loop.sh` | `_terminal_for` reads the whole snapshot, then matches it from a here-string |
| `scripts/night_shift_loop.test.sh` | `FAKE_SNAPSHOT_LAG` in the fake executor, and (S3c) |

## Tests written

- **(S3c)**: an Issue with an open PR is not selected while `snapshot` is still writing its second line.

## Deviations from plan

None. The change is Appendix A, applied test part first.

## Left open

`printf '%s' "$text" | grep -q` can also miss when the text has several lines (plan, "Out of scope"). It is
not changed here and is worth its own Issue.
