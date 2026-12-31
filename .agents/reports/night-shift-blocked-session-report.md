# Report: Night Shift — a blocked session stops the task, and an error result is a failure

**Plan**: `.agents/plans/night-shift-blocked-session.plan.md`
**Issue**: #133 (patches 5 and 8; patch 7 was handled by #129, #130 and #131)
**Branch**: `feat/133-night-shift-blocked-session`, from `main` @ `3c1bb2a`

## Summary
A phase session that ends with `is_error: true` now counts as failed even when it exits 0. A session that
cannot finish has one command for saying so, `night_shift_run.sh report <N> <text>`. The executor then stops
after that session with rc 7, posts the reason on the Issue and does not record the phase. The loop calls
this `blocked` and ends the pass, so the next Issue is not claimed for the same cause.

## Tasks completed
| Task | Result |
|------|--------|
| 1. An error result is a failed session | ✅ red (`(B8)`: `want '1' got '0'`, `want '' got 'plan'`), then green |
| 2. A session can report that it is blocked | ✅ red (9 failures in (B9), (B10), (C7); 15 sessions instead of 1), then green |
| 3. The loop and the runbook know rc 7 | ✅ red (only the "pushed as blocked" line of (D6b)), then green |
| 4. Every guard seen to fail | ✅ see below |
| 5. This report | ✅ |

## Files changed
| File | Change |
|------|--------|
| `scripts/night_shift_run.sh` | `is_error` → rc 1; the unattended note, the allow rule, `report`, rc 7 |
| `scripts/night_shift_run.test.sh` | New cases, listed under "Tests written" |
| `scripts/night_shift_loop.sh` | rc 7 is called `blocked` |
| `scripts/night_shift_loop.test.sh` | (D6b) |
| `.agents/reports/night-shift-loop-runbook.md` | §7: what the operator does with a blocked session |

## Validation results

### Suites
All 16 `scripts/*.test.sh` → rc 0.

### Guards (Task 4)
Each break was made in its own clone of the branch, and `git diff --numstat` showed one changed line in each.

| Break in `night_shift_run.sh` | rc | Observed |
|---|---|---|
| none (control) | 0 | all passed |
| the `is_error` line sets `rc=0` | 2 | `(B8)`: `want '1' got '0'`; phase recorded as `plan` |
| an old report is not removed before the session | 1 | `(B10)` left-over report: `want '0 validate' got '7 implement'` |
| blocked sets `rc=0` instead of 7 | 4 | `(B10)`: phase recorded; `(C7)`: rc 3 after 15 sessions |
| allow rule replaced by `Read` | 1 | `(B9)` the report command is allowed |
| no number check in `report_blocked` | 1 | `(B9)`: `want '2' got '0'` |
| failed comment silenced with `true` | 1 | `(B10)` said out loud: missing `could not be posted` |
| `_retry_note`: `-gt 0` → `-ge 0` | 1 | `(B-verdict)` first-attempt `run-implement` carries a retry note |

### E2E with real sessions (Appendix B)
Throwaway repos, a fake `gh` for the executor and a signed-out one for the session. $1.40 in total.

| Case | rc | Sessions | State | Comment on the Issue | Cost |
|---|---|---|---|---|---|
| `rule` (only the new rule allows it) | 7 | 1 | none | yes | $0.005 |
| `norule` (rule removed) | 0 | 1 | `plan` | no; the report command is in `permission_denials` | $0.005 |
| `dirty-old` (executor at `74ff193`) | 3 | 2, stopped by the probe's cap | `implement` | no | $0.26 |
| `dirty-new` | 7 | 1 | none | yes, names `README.md` | $0.32 |
| `red` (ordinary red gate) | 0 | 1 | `validate` | no | $0.26 |
| `retry` (the `/implement` after it) | 0 | 1 | `implement` | no; `greet.sh` fixed and committed, its test rc 0 | $0.31 |
| `unsat` (a check that can never pass) | 0 | 1 | `validate` | no | $0.25 |

### Gate
`bash .claude/validate.sh` → rc 0 with this report in place. Before it was written, the missing report was
the only failure.

## Tests written
- `night_shift_run.test.sh`: (B8), (B9), (B10) and (C7) new; one line added to (C-fail). (B-verdict) now
  asserts that a first attempt has no `Night Shift retry` text, because every session has a note.
- `night_shift_loop.test.sh`: (D6b).

## Deviations from plan
None in the code: the diff is identical to the plan's Appendix A. Two in the process: Tasks 2 and 3 were
taken through red and green at the same time and share one commit, because they touch different scripts and
suites. The suites, the Task 4 clones and the real sessions also ran at the same time.

## Not proven here
- A real session that exits 0 with `is_error: true` has not been seen. That part is a safety net.
- The comment was never posted with the real `gh`, because the repo is public. If posting fails, the log says
  so and the rc stays 7.
- Each real-session case ran once here. The plan's Assumptions table has the earlier runs.
- The reason is written by a model and posted on a public Issue. The note forbids secrets and file contents,
  but nothing enforces that.

## Next step
`/validate .agents/plans/night-shift-blocked-session.plan.md` in a fresh session. The runbook changed, so
Phase 3.5 re-runs its check blocks. The PR body needs `Closes #133`, one line saying that patch 7 was handled
by #129, #130 and #131 (without close, fix or resolve in front of them), and a `## 變更說明` section.
