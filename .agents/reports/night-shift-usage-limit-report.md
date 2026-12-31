# Report: Night Shift — a usage limit waits, and an interrupted retry costs no attempt

**Plan**: `.agents/plans/night-shift-usage-limit.plan.md`
**Issue**: #137
**Branch**: `feat/137-night-shift-usage-limit`, from `main` @ `482b264`

## Summary
A red `/validate` is now counted once, however often the retry after it is interrupted. A session that hits
a usage limit ends the executor with rc 8: the claim is dropped, the phase is not recorded, and the time of
the next try goes to `.night-shift/usage-limit`. The loop starts no session before that time, and the
operator gets one push per limit.

## Tasks completed
| Task | Result |
|------|--------|
| 1. One red gate is one attempt | ✅ red ((C8): `want '1' got '3'`; (q): `Unknown subcommand: count-red`), then green |
| 2. The executor recognises a usage limit | ✅ red (8 failures, all (C9)), then green |
| 3. The loop waits | ✅ red (8 failures, all (D9) and (D9b)), then green |
| 4. Runbook | ✅ the new grounding block gives the two expected lines |
| 5. Prove it, then this report | ✅ see below |

## Files changed
| File | Change |
|------|--------|
| `scripts/loop_state.sh` | `count-red`; `set-phase` re-arms it |
| `scripts/night_shift_run.sh` | Uses `count-red`; a re-plan that wrote nothing counts itself; usage limit → rc 8, release, wait, push |
| `scripts/night_shift_loop.sh` | No session before the recorded time; rc 8 is called `usage limit` |
| `scripts/loop_state.test.sh`, `scripts/night_shift_run.test.sh`, `scripts/night_shift_loop.test.sh` | See "Tests written" |
| `.agents/reports/night-shift-loop-runbook.md` | §7: what the operator does (nothing), with a grounded check |

## Validation results

### Suites
All 16 `scripts/*.test.sh` → rc 0. The flaky (S3a)/(S3b) assertion named in the plan did not fail in any run.

### Guards (Appendix C)
Each break was made in its own clone of the branch, and `git diff --numstat` showed one changed line in each.

| Break | Suite | rc | Observed |
|---|---|---|---|
| none (control) | run, loop | 0, 0 | all passed |
| `count-red` ignores `counted` | run | 4 | (C8) `want '1' got '3'` |
| `set-phase` does not reset `counted` | run | 14 | (C-fail) `want '0' got '3'` |
| no `incr-attempts` after a lost re-plan | run | 3 | (C-lost) `want '0' got '3'` |
| no `_release` after a limit | run | 5 | (C9) claim released: `want 'no' got 'yes'` |
| push on every limited session | run | 2 | (C9) `want '8 1' got '8 2'` |
| cost ignored | run | 1 | (C9) `want '8 2' got '8 1'` |
| marker kept after another outcome | run | 2 | (C9) `want 'no' got 'yes'` |
| any 429 is a usage limit | run | 1 | (C9) `want '1 yes no' got '8 no yes'` |
| no message match | run | 2 | (C9) `want '8' got '1'` |
| the loop does not wait | loop | 1 | (D9) unexpected `run 63` |
| marker kept on an empty queue | loop | 1 | (D9) `want 'gone' got 'present'` |

### E2E (Appendix B)
The real loop, executor and `claude` 2.1.358 against a local fake API, with a dummy token: no credit.

| Mode | First pass | Next poll | After the wait |
|---|---|---|---|
| `session` | executor rc=8, claimed=no pushes=1 sessions=1 | `no session before …`, pushes=1 sessions=1 | executor rc=8, claimed=no pushes=1 sessions=2 |
| `plain429` | executor rc=1, claimed=yes pushes=1 sessions=1 | pushes=1 sessions=1 | pushes=1 sessions=1 |

The push: `Night Shift usage limit #62: You've hit your 5-hour limit · resets 3:19am (Asia/Taipei) — back in
the queue, retried every 30 min`.

### Runbook block
Extracted from the runbook and run with the fakes from §3: `rc=0 dispatched=0 waiting=1`, then
`rc=0 dispatched=1 waiting=0`.

### Gate
`bash .claude/validate.sh` → rc 0 with this report in place, rc 1 before it was written.

## Tests written
- `loop_state.test.sh`: (q).
- `night_shift_run.test.sh`: (C8), (C9).
- `night_shift_loop.test.sh`: (D9), (D9b), and a fake executor that hits a limit.

## Deviations from plan
None in the code: the diff is identical to the plan's Appendix A. One in the process: Tasks 2 and 3 were taken
through red and green at the same time and share one commit, because they touch different scripts and suites.

## Not proven here
- A limit from the real API has not been seen with this code. After the first one, look for `executor rc=8`
  in the log.
- A limit that only a sub-agent hits was not probed.
- The "Known limits" in the plan still hold. The main one: a phase that needs more than a whole limit window
  starts again after every reset.

## Next step
`/validate .agents/plans/night-shift-usage-limit.plan.md` in a fresh session. The runbook changed, so
Phase 3.5 re-runs its check blocks. The PR body needs `Closes #137` and a `## 變更說明` section. The flaky
`_terminal_for` test described in the plan's "Out of scope" still needs its own Issue.
