# Report: Night Shift — fix the retry hand-off

**Plan**: `.agents/plans/night-shift-retry-handoff.plan.md`
**Issues**: #129, #130, #131 (references #133, which stays open for patches 5 and 8)
**Branch**: `feat/129-night-shift-retry-handoff`, from `main` @ `cb061bd`

## Summary
The executor now carries a red `/validate` into the retry. It keeps that session's text and gives it to
every later `/plan` and `/implement` of the task. It tells the re-plan session the exact path that
`/implement` will read, and does not record a re-plan that is not there. It commits the new plan itself,
on the task's branch only.

## Tasks completed
| Task | Result |
|------|--------|
| 1. Store: `verdict-file`, and `clear` removes the verdict | ✅ red (`Unknown subcommand: verdict-file`), then green |
| 2. A retry is told what failed (#130) | ✅ red (4 failures), then green |
| 3. The re-plan lands where `/implement` reads (#129) | ✅ red (5 failures), then green |
| 4. The executor commits the re-plan (#131) | ✅ red (1 failure: `want 'revised plan' got 'old plan'`), then green |
| 5. `/plan`, `/implement`, `/validate` texts agree | ✅ |
| 6. Every guard seen to fail | ✅ see below |
| 7. This report | ✅ |

## Files changed
| File | Change |
|------|--------|
| `scripts/loop_state.sh`, `scripts/loop_state.test.sh` | The store owns `<task>.verdict` |
| `scripts/night_shift_run.sh` | Keep the verdict, hand it over, pin and check the re-plan path, commit the re-plan |
| `scripts/night_shift_run.test.sh` | New cases, listed under "Tests written" |
| `.claude/commands/plan.md`, `implement.md`, `validate.md` | One sentence each |

## Validation results

### Suites
All 16 `scripts/*.test.sh` → rc 0.

### Guards (Task 6)
Each break was made in its own copy of the scripts. An unbroken control copy, run the same way, gave rc 0,
so the failures come from the breaks and not from copying.

| Break in `night_shift_run.sh` | rc | Observed |
|---|---|---|
| none (control) | 0 | all passed |
| `set -euo pipefail` → `set -eu` | 2 | `(B-validate-rc)`: `want '7' got '0'`; phase recorded as `validate` |
| `tail -c 20000` → `cat` | 2 | `(B-verdict-big)`: `want '0' got '126'`, `Argument list too long` |
| no `-- "$3"` on the commit | 1 | `(B-replan)` "nothing else": `other.txt` was committed too |
| branch check never true | 1 | `(C-fail)` "no commit on the clone's own branch": `want '1' got '2'` |
| `-gt 0` → `-ge 0` | 1 | `(B-verdict)` first-attempt `run-implement` carries a note |
| no "unchanged" check | 3 | `(B-replan-lost)` twice; `(C-lost)`: `/implement` and `/validate` run again |

### E2E with real sessions (Appendix C)
| | Old executor (`cb061bd`) | This branch |
|---|---|---|
| rc / phase | 0 / `plan` | 0 / `plan` |
| Plans in the worktree | `fix-greeting-text.plan.md`, `foo.plan.md` | `foo.plan.md` |
| Uncommitted | `fix-greeting-text.plan.md` | nothing |
| Top commit | `docs(plan): add foo plan` | `docs(plan): re-plan foo` |
| Lines at HEAD naming the failing check | 0 | 3 |
| Cost / time (a session really ran) | $0.31 / 12 s | $0.30 / 13 s |

### Gate
`bash .claude/validate.sh` → rc 0 with this report in place. Before it was written, the missing report was
the only failure.

## Tests written
- `loop_state.test.sh`: `(o)` `clear` removes the verdict.
- `night_shift_run.test.sh`: `(B-replan)` rewritten; `(B-replan-lost)`, `(B-replan-self)`, `(B-verdict)`,
  `(B-verdict-big)`, `(B-validate-rc)` and `(C-lost)` new; one line added to each of `(B-escalate)` and
  `(C-fail)`.

## Deviations from plan
None in the code: both `night_shift_run` files are byte-identical to the plan's appendices. One in the
process: Task 6 ran before the Task 5 text was committed. It does not depend on that text.

## Not proven here
- Real `/plan`, with its long prompt and high effort, was not run through a retry. The E2E uses a small
  stand-in command, as planned. If real `/plan` ignores the path, the task escalates.
- The executor's commit was not run under cron. If it fails, the drive stops with a "task stuck" push.

## Next step
`/validate .agents/plans/night-shift-retry-handoff.plan.md` in a fresh session. The PR body needs
`Closes #129`, `Closes #130` and `Closes #131` on separate lines, `Refs #133`, and a `## 變更說明` section.
