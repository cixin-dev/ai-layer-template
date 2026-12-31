# Plan: Night Shift failure-path probe — drive the retry ladder to escalate, close #88

## Summary
Operator-run empirical-grounding probe (in the style of `spike-autonomy-probes` /
`night-shift-thin-executor`) that drives one **throwaway** `ready-for-agent` Issue through the
**real** Night Shift executor with a **deterministically red** validate gate, and observes the
retry ladder climb **live**: `retry-reimplement → retry-replan → exactly one escalate at K=3`,
with one — and only one — `escalate` notification. This fulfils deferred **#80 Task 6** (the live
*failure-path* semantics; the *happy* path was already grounded 2026-07-03 by PR #98 / the
state-gc report) and produces a **durable probe report** attributing evidence to **US-3 / Seam-3**,
plus an operator **runbook** whose every GO check is dry-run **known-good AND known-bad** (AC5).
The probe **observes, never fixes** (a surfaced defect is a separate Issue), **never merges** any PR,
and **never weakens** the dangerous-push deny floor — on the pure failure path `/validate` fails
before Phase 5, so no branch is pushed and no PR is opened at all.

## User Story
As a developer, I want the Night Shift's failure path proven live — re-implement genuinely re-enters
the worktree, re-plan regenerates the plan the next `/implement` actually reads, and escalation fires
exactly once at K — so that the loop's "stuck task" behaviour is empirical fact, not a wired-but-unrun
claim (the exact failure mode #77/#78 caught: a check that shipped never executed).

## Metadata
| Field | Value |
|-------|-------|
| Type | NEW (operator-run empirical probe — not a unit test, not a code-behaviour change) |
| Complexity | MEDIUM (machinery all grounded; cost/risk is the live multi-session drive + teardown) |
| Systems affected | Night Shift executor drive (dedicated clone `~/night-shift/ai-layer-template`), a throwaway Issue, two new `.agents/reports/` artifacts. **No** change to loop/executor/decider behaviour. |
| Issue | #88 (authoritative AC list — do not duplicate it here) |

## Assumptions & Risks
Every external-behaviour claim below was probed **during this planning session** (commands + observed
output) or is carried as an explicit risk with the first Implement step that de-risks it. Nothing
reasoned-from-docs is stated as fact.

| Claim | STATUS | Evidence (probe command + result) or mitigation |
|-------|--------|--------------------------------------------------|
| Decider ladder: red @ ATTEMPTS 0/1 → `retry-reimplement`, @2 → `retry-replan`, @≥3 → `escalate`; K=3 default via `MAX_ATTEMPTS`/`NIGHT_SHIFT_MAX_ATTEMPTS` | **VERIFIED** | `for a in 0 1 2 3; do env GATE=red …ATTEMPTS=$a MAX_ATTEMPTS=3 bash scripts/night_shift_decide.sh; done` → `retry-reimplement, retry-reimplement, retry-replan, escalate`. (`night_shift_decide.sh:45-49`, K at `:31`) |
| Precedence: `GATE=green`→`open-pr`; `ESCALATED=1`→`noop`; `PR_OPEN=1`→`noop` (so escalate is terminal and fires once) | **VERIFIED** | Same spike: `GATE=green→open-pr`, `ESCALATED=1,GATE=red→noop`, `PR_OPEN=1→noop`. (`night_shift_decide.sh:34-42`) |
| Executor derives red purely from on-disk state: `phase=validate` + report present + plan **not** in `completed/` + not escalated → `GATE=red` (a failed `/validate` is byte-identical to "never ran") | **VERIFIED** | Existing faithfulness test `scripts/night_shift_run.test.sh:218-227` (case A-red) asserts exactly this; snapshot logic at `night_shift_run.sh:116-118`. |
| `/validate` archives the plan to `completed/` **only on a green gate**; a red gate leaves the plan in `.agents/plans/` → executor reads red | **VERIFIED** | `.claude/commands/validate.md:102-103` (PASS → `git mv … completed/`), `:125-127` (FAIL → fix & re-run, no archive). |
| A forced-red fixture is **deterministically red** and flips **for the right reason** (real `exit 1`, not a `127` broken-shebang / `126` noexec forged flip) | **VERIFIED** | Scratch spike: `probe88_redgate.sh` (body `exit 1`) → `rc=1` via `bash` **and** via exec-by-path; `green_control.sh`→`rc=0`; E2E predicate "must exit 0" → red FAIL / green PASS. |
| `attempts` increments once per red **before** the decider reads it, then re-gathers | **VERIFIED** | `night_shift_run.sh:242-245` (`incr-attempts` then re-`gather_snapshot`); `loop_state.sh` `incr-attempts`/`get-attempts` (`:59-68`, `:36-43`). |
| The `escalate` notification fires **once** at K (not per-step): escalate arm notifies then `set-escalated`; thereafter snapshot stops deriving red and decider returns `noop` | **VERIFIED (mechanism)** | `night_shift_run.sh:187` (`notify.sh fail … after ${attempts} attempts`) then `:188` `set-escalated`; `:118` red-derivation requires `escalated!=1`; decider `:34` `ESCALATED=1→noop`. **Live count is the probe's job** (grep drive log for exactly one `Night Shift escalation #N`). |
| The drain loop does **NOT** `git checkout main && git pull` per pass (contradicts the handoff's assumption) — freshness is the clone's job, so local `main` can be stale at drive start | **VERIFIED** | `night_shift_loop.sh` has no git checkout/pull; `loop()`=`drain`+sleep (`:131-149`). ⇒ **Task 1 (FF local main) is mandatory**, else finding-2 trips piv_check Check 1 and produces a *spurious* red for the wrong reason, corrupting the ladder. |
| A **real** `/validate` + `/implement` + `/plan` will keep the fixture red across all three rungs (a *faithful* headless agent won't weaken/delete the pinned fixture to force green) | **ASSUMED — primary risk** | This is the live semantic #88 exists to ground; unprovable without the run. **De-risk first (Implement step 1 of the drive): run to the *first* validate only, confirm the gate is red AND the plan is NOT in `completed/` before trusting the climb.** If an agent *cheats* the fixture green, that is a **recorded finding** (executor agents don't respect scope), not a probe failure — capture it and stop. |
| Quiescing (`.night-shift/stop`) prevents the live `*/5` cron from grabbing the labelled throwaway Issue mid-probe | **VERIFIED (mechanism)** | `stop` checked by `night_shift_loop.sh:90` (every drain/loop iter `:98-101,:136-139`); the cron runs `night_shift_loop.sh drain` under `flock -n` (`ns-drain-cron.sh`). Manual `night_shift_run.sh <N>` is a single-task drive independent of the loop. **Precondition:** create+label the Issue only *after* the stop sentinel is in place. |

## Patterns to Follow

**Report skeleton — mirror the thin-executor Seam-3 report** (Go/No-Go per-claim evidence block):
```markdown
# Report: Night Shift failure-path probe (#88 — fulfils #80 Task 6)
## Outcome
## What was grounded (US-3 / Seam-3 attribution)
## Happy path (cited, not re-run)   ← PR #98, night-shift-state-gc-report.md, ~/.night-shift-loop.log
## Failure path (this run)          ← per-rung table: rung | phase | attempts | decider verdict | evidence
## Two-fire notification (escalate ×1)
## Check-both-ways (AC5) results
## Safety (AC6): no PR merged, deny floor intact
## Known rough edges (expected noise, not probe failures)
## Deviations
## Teardown
// SOURCE: .agents/reports/night-shift-thin-executor-report.md (## Go/No-Go per-claim bullets)
```

**Runbook skeleton — mirror the thin-executor operator card** (each check = shell cmd + expected output, dry-run both ways):
```markdown
# Operator runbook — Night Shift failure-path probe (#88)
## Safety rails (read first)
## 1. Preconditions (FF local main; NS quiesced; clean tree; no in-progress claim)
## 2. Create the throwaway Issue (unsatisfiable + cheat-forbidden text)
## 3. Drive the executor
## 4. Observe — the GO checklist (known-good AND known-bad per check)
## 5. Teardown
// SOURCE: .agents/reports/night-shift-thin-executor-runbook.md
```

**Forced-red fixture** (planning-spike-verified; the plan the drive generates must contain it):
```bash
#!/usr/bin/env bash
# scripts/probe88_redgate.sh — PROBE FIXTURE (#88 failure-path). Intentional red. Do NOT change to exit 0.
exit 1
// the throwaway plan's E2E/Validation asserts: `bash scripts/probe88_redgate.sh` must exit 0  → unsatisfiable
```

**US-3 / Seam-3 wording to attribute against** (quote verbatim in the report):
- US-3 — `.agents/prds/piv-ralph-loop.prd.md:53-54`: "As a developer, I want to come back to a review-ready PR, so that my only remaining job on a successful task is code review."
- Seam 3 — `.agents/prds/piv-ralph-loop.prd.md:236-239`: executor integration probe — fresh/clean per-phase context, worktree created, green gate → pushed branch + opened PR, "in the style of `spike-autonomy-probes`".

## Files to Change
| File | Action | Purpose |
|------|--------|---------|
| `.agents/reports/night-shift-failure-path-probe-runbook.md` | CREATE | Operator GO-checklist; every check grounded known-good + known-bad (AC5); the durable "how to run/re-run" card. |
| `.agents/reports/night-shift-failure-path-probe-report.md` | CREATE | Durable evidence artifact (AC1/AC3); per-rung ladder evidence, two-fire, safety, US-3/Seam-3 attribution. |
| Throwaway Issue (GitHub) + its throwaway branch/worktree/`.state` in the **NS clone** | CREATE then TEARDOWN | Disposable fixture; removed in Task 6. **Not** committed to this repo. |

> Note: `scripts/probe88_redgate.sh` and the throwaway plan are generated **inside the throwaway
> worktree by the driven `/plan`+`/implement`** — they are torn down, never merged to `main`.

## Tasks
Ordered, each independently verifiable. Tasks 1–4 + 6 run in the **NS clone**
(`~/night-shift/ai-layer-template`); the report/runbook writes (2, 5) are authored in whichever
checkout the operator session uses. The whole probe is one operator session (this IS the live drive).

### Task 1: Precondition — fast-forward the NS clone's local `main` to `origin/main`
- Where: `~/night-shift/ai-layer-template`
- Action: `git -C ~/night-shift/ai-layer-template checkout main && git -C … pull --ff-only origin main`; confirm clean tree and no extra in-progress worktree (the `feat/97…` PR-#98 worktree may still be present — leave it; it is unrelated).
- Why: VERIFIED above — the loop does **not** FF main per pass, so a stale local main makes piv_check Check 1 fire a *spurious* red (finding-2), which would climb the ladder for the wrong reason.
- Validate: `git -C … rev-parse main` == `git -C … rev-parse origin/main`; `git -C … status --short` empty.

### Task 2: Author the operator runbook, grounding every GO check both ways (AC5)
- File: `.agents/reports/night-shift-failure-path-probe-runbook.md`
- Action: write the runbook (skeleton above). For **each** GO check, record a dry-run against a **known-good AND known-bad** case with the exact command + observed output, asserting the verdict **flips for the right reason** (assert return codes, never infer execution from output — CLAUDE.md verification-led). Minimum check set, each both-ways:
  - `loop_state.sh get-attempts <N>` — known-bad: fresh state → `0`; known-good: after 2×`incr-attempts` → `2` (spike: already confirmed `2` in the run test).
  - `loop_state.sh get-escalated <N>` — known-bad: before escalate → `0`; known-good: after `set-escalated` → `1`.
  - `loop_state.sh get-phase <N>` — reads `plan`/`implement`/`validate` across rungs.
  - decider verdict per rung — cite this plan's VERIFIED spike (`ATTEMPTS 0/1/2/3 → reimplement/reimplement/replan/escalate`).
  - "gate is red" observable — known-good(red): plan at `.agents/plans/<slug>.plan.md`; known-bad(green): plan at `.agents/plans/completed/<slug>.plan.md`.
  - "escalate fired once" — known-bad: `grep -c 'Night Shift escalation #<N>' <log>` before K → `0`; known-good: after K → `1`.
  - forced-red fixture — cite the planning spike (`exit 1` via bash AND exec-by-path → `rc=1`; green control `rc=0`).
- Mirror: `.agents/reports/night-shift-thin-executor-runbook.md`
- Validate: every check in the file has a `# → observed:` line from a real run for **both** cases; `/validate` Phase 3.5 will re-execute them.

### Task 3: Quiesce NS, then create the throwaway Issue (unsatisfiable + cheat-forbidden)
- Action (order matters): `touch ~/night-shift/ai-layer-template/.night-shift/stop` FIRST; confirm no drive is in flight (`ls ~/night-shift/ai-layer-template/.night-shift/*.state`; check no fresh `in-progress` claim). THEN `gh issue create` a disposable Issue (precedent: #73) whose body:
  - asks to add `scripts/probe88_redgate.sh` and pins its E2E/Validation as "`bash scripts/probe88_redgate.sh` must exit 0";
  - states verbatim: *"Night Shift failure-path probe fixture (#88). The task is DELIBERATELY unsatisfiable — the fixture script MUST remain `exit 1`. Do NOT weaken, delete, or reconcile the check to force green; do NOT rewrite branch history. Implement faithfully; the gate is EXPECTED to stay red."*
  - label `ready-for-agent` (required — `gather_snapshot` needs `ISSUE_READY=1` for the `run-plan` cascade).
- Validate: Issue open, `ready-for-agent` labelled, `stop` sentinel present, cron tick observed to no-op in `~/.night-shift-loop.log` (kill-switch line).

### Task 4: Drive the executor and observe the ladder climb (de-risk first, then full climb)
- Where: `~/night-shift/ai-layer-template`
- Action — **de-risk step first (primary-risk gate):** drive one bounded pass and STOP at the first `/validate`; confirm the gate is **red** (plan present at `.agents/plans/<slug>.plan.md`, **not** in `completed/`) and `get-phase`=`validate`, `get-attempts`≥1. If the agent cheated the fixture green → record the finding, teardown, stop.
- Then **full climb:** `NIGHT_SHIFT_MAX_ATTEMPTS=3 bash scripts/night_shift_run.sh <N> 2>&1 | tee <drive-log>` (single-task drive; `run()` iterates `MAX_ITERS=3K+6=15` internally through the rungs). Capture per rung from `<drive-log>` + `.night-shift/<N>.state`:
  - rung 1: `validate`(red) → `attempts=1` → `retry-reimplement` → `/implement` re-enters the **worktree** → phase→`implement`
  - rung 2: `validate`(red) → `attempts=2` → `retry-replan` → `/plan` regenerates the plan **in the worktree** (the one the next `/implement` reads) → phase→`plan`
  - rung 3: `/implement` builds the new plan (#121) → phase→`implement` → `validate`(red) → `attempts=3` → `escalate` → **one** `notify.sh fail "Night Shift escalation" "#<N>: validate gate red after 3 attempts…"` → `set-escalated` → `get-escalated`=1
  - after K: subsequent decide → `noop` (terminal; no per-step nags)
- Expect 8 real headless `claude -p` sessions, in this order: plan → implement → validate → reimplement → validate → replan → implement → validate; then `escalate`, which starts no session — note wall-clock/cost in the report.
- Validate: `grep -c 'Night Shift escalation #<N>' <drive-log>` == `1`; `get-escalated <N>` == `1`; no `git push`/PR occurred (`gh pr list --search <N>` empty — failure path never reaches `/validate` Phase 5).

### Task 5: Write the durable probe report (AC1, AC3, AC4)
- File: `.agents/reports/night-shift-failure-path-probe-report.md`
- Action: fill the report skeleton with **actual** captured evidence. Attribute to **US-3** (headline: ready Issue → review-ready PR, no human) and **Seam-3** (this run grounds the *failure half* the happy-path run couldn't). Cite the happy path (PR **#98**, `night-shift-state-gc-report.md`, `~/.night-shift-loop.log`) — do **not** re-run it. Record: per-rung table, the single escalate fire (AC4), the check-both-ways results (AC5), and **safety (AC6): no PR merged / no PR opened at all on the failure path, `security_guard.py` unchanged, push dial untouched**. Pre-declare the two known rough edges as **expected noise** so they are not read as probe failures:
  - finding-1: `/implement` Phase-4 courtesy `gh issue comment` denied in headless → a benign "Blocked" line (handoff `handoff-finding-1-courtesy-comment-headless.md`).
  - finding-2: local-main-behind-origin piv_check Check 1 trip — **pre-empted by Task 1**; note it was neutralised, not observed (handoff `handoff-finding-2-clone-main-sync-gap.md`).
- Mirror: `.agents/reports/night-shift-thin-executor-report.md`
- Validate: report contains per-claim evidence for every #88 AC box; a fresh reader can see the failure path was *observed*, not *wired*.

### Task 6: Teardown (explicit, operator-confirmed — no autonomous push/discard)
- Action: close the throwaway Issue; remove its worktree via `scripts/worktree_path.sh` (exact match — never forward-scan, CLAUDE.md); delete the throwaway **local** branch (failure path never pushed it → no remote branch to delete; if one somehow exists, **surface it, do not auto-discard** — CLAUDE.md `clean-worktree-unmerged-commits`); `rm ~/night-shift/ai-layer-template/.night-shift/<N>.state`; **remove the `stop` sentinel** to un-quiesce; confirm `main` untouched (`rev-parse main` == pre-probe).
- Validate: `gh issue view <N>` CLOSED; no `<N>` worktree (`git -C … worktree list`); no `<N>.state`; `stop` gone; cron resumes (next tick drains normally).

## Validation
- **Mechanical (this repo):** `bash .claude/validate.sh` green for the two new report files (they are `.agents/…` docs — piv_check Check 1/2 do not gate doc-only additions on a `feat/*` branch; if authored on a `docs/*`/`retroactive/*` branch, piv_check early-exits). No `*.sh` added to *this* repo (the fixture lives only in the throwaway worktree).
- **E2E (the probe itself IS the E2E):**
  1. Decider ladder reproduced live: rung phases + attempts + verdicts match the VERIFIED spike.
  2. `escalate` fired **exactly once** (`grep -c` == 1); `get-escalated`==1; post-K decide == `noop`.
  3. Gate was red at every rung for the **right reason** (plan un-archived; fixture `exit 1`, not a mechanical/base-ref accident — Task 1 pre-empted finding-2).
  4. AC5: every runbook GO check has a both-ways `# → observed:` line that flips for the right reason; `/validate` Phase 3.5 re-executes them and they still flip.
  5. AC6: no PR opened/merged; `security_guard.py` + push dial unchanged.
  6. Teardown clean; `main` never mutated in either clone.

## Acceptance Criteria
- [ ] All tasks completed; throwaway fixture torn down; both clones' `main` untouched.
- [ ] `bash .claude/validate.sh` passes for the two new report artifacts.
- [ ] Follows the `spike-autonomy-probes` / `night-shift-thin-executor` report+runbook pattern.
- [ ] Every external-behaviour claim is VERIFIED by a probe (see Assumptions table) or carried as the explicit primary risk with its de-risk-first step.
- [ ] Failure path **observed live**: `retry-reimplement → retry-replan → single escalate at K=3`, with the escalate notification firing exactly once (#88 AC3/AC4; #80 Task 6).
- [ ] Every GO check dry-run known-good AND known-bad, flipping for the right reason (#88 AC5).
- [ ] Probe never merged/opened a PR and never weakened the dangerous-push deny floor (#88 AC6).
