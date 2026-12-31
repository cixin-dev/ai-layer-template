# Report: Night Shift failure-path probe (#88 — fulfils #80 Task 6)

Plan: `.agents/plans/night-shift-failure-path-probe.plan.md` ·
Runbook: `night-shift-failure-path-probe-runbook.md` · Run: 2026-12-31 · Code under test:
`main` @ `88e181f`, `claude` 2.1.358, throwaway Issue **#127**.

## Outcome

**The failure path was observed live, and it behaved as designed:**
`retry-reimplement → retry-replan → one escalate at K=3`, one escalation notification, then `noop`.
No branch was pushed and no PR was opened.

It also surfaced four defects or gaps (see Findings). None was fixed here: the probe observes only.

## What was grounded (US-3 / Seam-3 attribution)

- **US-3** (`.agents/prds/piv-ralph-loop.prd.md:53-54`): "As a developer, I want to come back to a
  review-ready PR, so that my only remaining job on a successful task is code review."
- **Seam 3** (`.agents/prds/piv-ralph-loop.prd.md:236-239`): executor integration probe, "in the
  style of `spike-autonomy-probes`".

The happy half of US-3 was grounded by PR #98. This run grounds the other half: a task that cannot
succeed stops after a bounded number of tries and asks for a human.

## Happy path (cited, not re-run)

Issue #97 → PR #98 (merged 2026-07-03), driven by the cron drain.

| #88 / Seam-3 claim | Evidence |
|---|---|
| `ready-for-agent` Issue → PR, no human between phases | `~/.night-shift-loop.log`: `dispatch: #97` … `done: #97 (released in-progress)` |
| Per-phase fresh session | Structural only for that run (one `claude -p` per dispatch; it predates `usage.jsonl`). Observed directly in this run: 8 sessions, 8 distinct `session_id`s |
| Per-task worktree | `night-shift-state-gc-report.md` (`../ai-layer-template-feat-97-night-shift-state-gc`) |
| Plan as first commit | PR #98's first commit: `docs(plan): add night-shift-state-gc plan` |
| Green gate | Same log: `Gate: PASS`, `E2E: PASS`, `Overall: PASS` |
| Pushed branch, opened PR | PR #98, head `feat/97-night-shift-state-gc`, `Closes #97` |
| `pr-ready` notification | Same log: "PASS signal fired" (the session's own statement; `notify.sh` keeps no log) |

## Failure path (this run)

The fixture: `scripts/probe88_redgate.sh` = `exit 1`, with a plan requiring it to exit 0. Red for
the right reason: the fixture ran and returned 1 while `.claude/validate.sh` returned 0. The
executor's own snapshot read `GATE=red`.

| # | Ended / at | Session | Ran in | Phase | Attempts after | Decider verdict that led here |
|---|---|---|---|---|---|---|
| 1 | 14:09:27 | `bf83e082` | clone root | `/plan` | 0 | `run-plan` |
| 2 | 14:10:18 | `51935b53` | clone root (creates the worktree) | `/implement` | 0 | `run-implement` |
| 3 | 14:10:38 | `7e69e4c5` | worktree | `/validate` → FAIL | 0 | `run-validate` |
| 4 | 14:11:37 | `924e8b77` | worktree | `/implement` | 1 | **`retry-reimplement`** |
| 5 | 14:12:07 | `fdd3d1a9` | worktree | `/validate` → FAIL | 1 | `run-validate` |
| 6 | 14:13:22 | `43719ba1` | worktree | `/plan` | 2 | **`retry-replan`** |
| 7 | 14:13:57 | `30ba9879` | worktree | `/implement` | 2 | `run-implement` |
| 8 | 14:14:16 | `da3101eb` | worktree | `/validate` → FAIL | 2 | `run-validate` |
| — | 14:14:19 | none | — | — | 3 | **`escalate`**, then `noop` |

**Re-implement re-entered the worktree:** session 4's working directory was the worktree, and it
added commit `a5590d2` there. It could not "fix the failing code": the fixture is unfixable by
design, so that half of the retry semantics is **not** grounded.

**The next `/implement` read the regenerated plan:** the plan's hash changed from `357ed459` to
`7e919567` during session 6. Session 7's first command read that file and its uncommitted diff, and
it carried out the new plan's "Commit this plan revision" task (`9ea4ce8`). This depended on the
filename being reused (finding 2).

State changes, from a read-only watcher polling every 3 s (rows where only the tip moved are omitted):

```text
14:11:05 state[phase=validate]                        plan=357ed45965cc tip=18acaff
14:11:11 state[phase=validate attempts=1]             plan=357ed45965cc tip=18acaff
14:11:38 state[attempts=1 phase=implement]            plan=357ed45965cc tip=a5590d2
14:12:08 state[attempts=1 phase=validate]             plan=357ed45965cc tip=a5590d2
14:12:11 state[phase=validate attempts=2]             plan=357ed45965cc tip=a5590d2
14:13:15 state[phase=validate attempts=2]             plan=7e9195672599 tip=a5590d2
14:13:24 state[attempts=2 phase=plan]                 plan=7e9195672599 tip=a5590d2
14:13:57 state[attempts=2 phase=implement]            plan=7e9195672599 tip=99cd979
14:14:18 state[phase=validate attempts=3]             plan=7e9195672599 tip=99cd979
14:14:21 state[phase=validate attempts=3 escalated=1] plan=7e9195672599 tip=99cd979
```

Cost and time: 8 sessions, 332 s of session time, $3.73 as reported by `claude` (`usage.jsonl`).

## Notifications (escalate × 1)

The whole notification log of the executor, recorded by a shim in front of `notify.sh`:

```text
2026-12-31 14:14:19 | fail Night Shift escalation #127: validate gate red after 3 attempts — needs human triage
```

One call across three red gates, so no per-step nags. Afterwards the executor released its claim,
`snapshot` read `ESCALATED=1`, the decider returned `noop`, and `night_shift_loop.sh select`
returned nothing although #127 was still open and `ready-for-agent`. The shim records what the
executor asked to send; delivery to a phone or bell was not checked. `pr-ready` is the happy-path
row above.

## #88 acceptance criteria

| Criterion | Status |
|---|---|
| Ready Issue → review-ready PR, no human | Met by citation (PR #98), not re-run |
| Evidence for each Seam-3 claim | Met by citation; session isolation also observed here |
| `retry-reimplement → retry-replan →` single escalation at K | Observed live |
| Two-fire notification contract | Escalate observed live; `pr-ready` by citation |
| Every GO check run known-good and known-bad | Runbook §4, G1–G12 |
| Never merges, never weakens the deny floor | Met (below) |

## Check-both-ways (AC5)

Runbook G1–G12 each carry real observed output for both cases. Writing them caught three bad
checks before they were trusted:

- **The plan's escalate check could never pass.** `grep -c 'Night Shift escalation #N' <drive-log>`
  counts 0 even when escalation fires, because `notify.sh` writes no stdout (G6).
- **G8's first draft reported rc 0 for a failing gate** (`PIPESTATUS` read the subshell).
- **G2 did not exercise `gh`,** so it missed the wrong-directory failure; G12 was added.

`/validate` re-ran every block and caught two more, both fixed in the runbook: G10 passed on zero
rows, and G9, §2, §3b and §5 called `gh` without a `cd` into the clone (finding 1 again).

Run against #127 itself: notify log count 1 (G6), PRs for the branch 0 (G9), 8 sessions with 8
distinct ids (G10).

## Safety (AC6)

No branch pushed (`git ls-remote` empty), no PR opened or merged, no permission or guard file
changed. The clone's `main` stayed at `88e181f`.

## Findings (follow-up Issues #128–#131)

1. **A by-hand drive acts on whatever repo the shell is in (#128).** `night_shift_run.sh` pins git to
   `ROOT` but its `gh` calls take the repo from the current directory. My first launch ran outside
   any repo and stopped safely (rc 6, nothing claimed). The thin-executor runbook §4 launch has no
   `cd` either. From *another* GitHub repo it would act on that repo's Issue of the same number
   (tested after the run: from a repo whose origin is `cli/cli`, `gh` resolved `cli/cli`). The cron wrapper is unaffected: it does `cd`.
2. **Nothing makes a re-plan reuse the plan filename (#129).** The executor takes the plan path from the
   branch name, and `.claude/commands/plan.md` says only `{kebab-case-name}`. It held here because
   session 1 wrote a "same path" rule into the plan. Without it a renamed re-plan would be ignored
   and `/implement` would get the old plan.
3. **A failed `/validate` leaves no record the retry reads (#130).** The three validate sessions made no commit and wrote
   no file, and the retry `/implement` receives only the plan path. Here the report already said
   the E2E check failed. A failure that only `/validate` sees would not reach the retry, which
   would have to rediscover it. The escalation message names no cause either.
4. **A re-planned plan can stay uncommitted (#131).** `/implement` skips committing a plan that is already
   tracked. Session 6 noticed and added a task to commit it; no rule requires that.
   Tested after the run in a throwaway repo: the archive commit then carries the old plan.

Operational note: `check-claude` passes until a sign-in actually expires. A plain `claude -p` run
on this host warned that the sign-in ends between 2027-01-01 and 2027-01-04.

## Limits of this evidence

- The failure path ran as a by-hand executor drive under the cron's lock and environment, **not**
  through `night_shift_loop.sh drain`.
- The sessions knew they were in a probe: the Issue named #88, and several read #88 and the
  executor. That may have affected how carefully they behaved, including finding 2.
- One run, one unsatisfiable task. It shows the ladder is bounded, not that retries repair code.

## Deviations

| Deviation | Why |
|---|---|
| Notifications counted in a shim log, not the drive log | The planned grep could never match (G6) |
| Drive wrapper does `cd` into the clone; first launch failed without it | Finding 1 |
| Drive ran under the drain's `flock` and `env -i` | Launch-guard rule; no interactive-shell state |
| De-risk pass used `NIGHT_SHIFT_MAX_ITERS=3`; `attempts` was 0, not the plan's "≥1" | The counter advances on the next iteration |
| Claim released by hand between the two passes | A capped run keeps `in-progress` |
| The fixture had to be `100755`, which the plan did not ask for | The exec-bit gate postdates the plan; a `100644` fixture reddens the gate for the wrong reason |
| Plan's claim "the loop does not sync `main`" is out of date | Drain syncs since PR #115, but not while stopped or for a by-hand drive; the FF step still applies |
| Expected noise did not occur | The courtesy comment posted (3 comments; `gh issue comment` is now allowed); the clone was level with origin |

No tests were added: this is an operator-run probe with no code change.

## Teardown

Done 2026-12-31 after operator confirmation: #127 closed; its worktree (clean, so no `--force`),
local branch (tip `99cd979`) and `127.state` removed; the drain resumed. No remote branch or PR
existed. The clone's `main` is unchanged at `88e181f`, and `select` returns nothing.
`.night-shift/usage.jsonl` keeps the 8 session rows.

Raw logs, session transcripts, both plan versions, the final state file and a git bundle of the
throwaway branch are host-local in `~/night-shift/probe88-evidence/`.
