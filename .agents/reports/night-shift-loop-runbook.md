# Operator runbook — Night Shift outer loop (`night_shift_loop.sh`, #63)

The outer loop drains the `ready-for-agent` Issue queue one task at a time: it selects the
next grabbable Issue and hands it to the thin executor (`night_shift_run.sh`), running
back-to-back while work exists and sleeping ~5 min only when the queue is empty. Serial (one
task at a time), with a file + signal kill switch.

---

## 1. Purpose + safety rails (read first)

- Run **only in the dedicated Night Shift clone**, never your working checkout. Sharing one
  checkout re-creates the HEAD race (ADR-0024 / CLAUDE.md do-not).
- The loop drives **real** PRs — it spends subscription credit for every Issue it touches.
- Leave the **dangerous-push floor on** (`security_guard.py`, ADR-0020). It never merges.
- `CONCURRENCY` defaults to 1. Setting it above 1 exits non-zero (v1 is intentionally serial).

---

## 2. Preconditions

Reuse the executor runbook §1 in full — all four preconditions apply:

1. No `ANTHROPIC_API_KEY` shadowing the subscription.
2. The spawner the *script* resolves clears the floor and is signed in (`check-claude`), and headless `-p` works (subscription auth).
3. `git push` dial graduated to `allow` by the **operator** by hand (agent can't self-modify).
4. Dedicated clone on `main` (`NS_CLONE=~/night-shift/ai-layer-template`).

See `.agents/reports/night-shift-thin-executor-runbook.md §1` for the check commands.

---

## 3. Dry-run first (read-only, no credit)

```bash
NS_CLONE=~/night-shift/ai-layer-template
bash "$NS_CLONE/scripts/night_shift_loop.sh" select
```

Prints the Issue number the loop would grab next. Nothing is dispatched. If the output is
empty, the queue is empty — nothing will run. A `gh issue list failed` line means the queue
could not be read, not that it is empty.

**Grounding evidence (dry-run against known-good AND known-bad, zero credit):**

```bash
# Setup
PROBEDIR=$(mktemp -d)
cat > "$PROBEDIR/gh-good" << 'EOF'
#!/usr/bin/env bash
case "$1 $2" in "issue list") printf '62\tready-for-agent\n' ;; esac; exit 0
EOF
cat > "$PROBEDIR/gh-empty" << 'EOF'
#!/usr/bin/env bash
case "$1 $2" in "issue list") : ;; esac; exit 0
EOF
cat > "$PROBEDIR/run" << 'EOF'
#!/usr/bin/env bash
case "$1" in snapshot) printf 'PR_OPEN=0\nESCALATED=0\n' ;; esac; exit 0
EOF
chmod +x "$PROBEDIR/gh-good" "$PROBEDIR/gh-empty" "$PROBEDIR/run"
mkdir -p "$PROBEDIR/state"

# known-good: a ready issue → prints 62
NIGHT_SHIFT_GH="$PROBEDIR/gh-good" NIGHT_SHIFT_RUN="$PROBEDIR/run" \
  NIGHT_SHIFT_STATE_DIR="$PROBEDIR/state" \
  bash scripts/night_shift_loop.sh select
# → observed: 62  ✓

# known-bad: empty queue → empty output
NIGHT_SHIFT_GH="$PROBEDIR/gh-empty" NIGHT_SHIFT_RUN="$PROBEDIR/run" \
  NIGHT_SHIFT_STATE_DIR="$PROBEDIR/state" \
  bash scripts/night_shift_loop.sh select
# → observed: (empty)  ✓
```

---

## 4. Start

**Persistent (long-lived background process):**
```bash
cd "$NS_CLONE"
# optional: NIGHT_SHIFT_POLL_INTERVAL=300 (default) — seconds between idle polls
bash scripts/night_shift_loop.sh &
```
Runs one Issue at a time, sleeping between polls when the queue drains. Logs go to stdout.

**Cron (external poll cadence, one drain per invocation) — flock-guarded:**
```cron
*/5 * * * * cd ~/night-shift/ai-layer-template && flock -n -E 0 ~/.night-shift-loop.lock bash scripts/night_shift_loop.sh drain >> ~/.night-shift-loop.log 2>&1
```
Cron supplies the poll cadence; `drain` does one pass and exits. The `flock -n -E 0` guard is
**not optional**: a PIV drive runs many minutes — longer than the 5-min tick — so without the
lock the next tick would start a SECOND concurrent executor on the next Issue (two `claude -p`
sessions doing `git pull`/`push` in one clone = the HEAD race, ADR-0024). `-n -E 0` makes an
overlapping tick a clean no-op (exit 0, no cron mail). No per-call `env -u ANTHROPIC_API_KEY`
scrub is inlined here: ADR-0024 makes the host's **unexported** `ANTHROPIC_API_KEY` an
operational precondition — the fix is a clean host, not scrubbing at every launch. The deployed
form lives in the `~/night-shift/ns-drain-cron.sh` wrapper (which also bakes cron's stripped
PATH/HOME); the crontab line above inlines the same `flock` guard (and, like the wrapper should,
no `env -u`). Simpler for cron; persistent (above) is better for
zero-idle throughput (drain re-selects immediately after each executor returns).

**Grounding evidence (flock no-op on contention, zero credit):**

```bash
LOCK=$(mktemp)
exec 9>"$LOCK"; flock -n 9              # hold the lock (simulates an in-flight drain)
flock -n -E 0 "$LOCK" echo RAN; echo "contended rc=$?"
# → observed: (no "RAN" printed), contended rc=0  ✓  (overlapping tick skipped cleanly)
flock -u 9                             # release (in-flight drain finished)
flock -n -E 0 "$LOCK" echo RAN; echo "free rc=$?"
# → observed: RAN, free rc=0  ✓  (next tick runs)
exec 9>&-; rm -f "$LOCK"
```

**Self-sync — no hand-pull.** Every `drain` pass first fast-forwards the clone's `main` to
`origin/main`, queue-independent, and finishes the pass on the pulled code — a merged fix
reaches the Night Shift within one tick. (Before this, only a PIV drive pulled; an idle queue
froze the clone two months at `6a8cc5c` — retroactive: night-shift-clone-auto-pull.) A clone
that cannot fast-forward — off `main`, diverged, a local edit the pull would overwrite, fetch
failing — is **refused**: nothing dispatches, the log carries `sync: REFUSED — <reason>` every
pass, and one `Night Shift sync refused` push fires per streak. Dirty alone is **not** refused:
edits the pull doesn't touch, and untracked files (plan drafts), ride along (plain ff-only, like a
hand `git pull --ff-only`). Fix the clone by hand; the next tick recovers on its own. The
kill switch suspends the sync too — a stopped clone is yours to work in. Covered by
`scripts/night_shift_loop.test.sh` Slice Y (real-git fixture, known-bad → known-good).

Serial (dial = 1): only one Issue runs at a time.

---

## 5. Kill switch / stop

**Graceful stop** (stops before the next task/poll; an in-flight task finishes first):
```bash
NS_STATE="${NS_CLONE}/.night-shift"
touch "$NS_STATE/stop"
# → loop prints "kill switch: $NS_STATE/stop present — stopping loop" at the next check
```

**Resume** (clear the stop file):
```bash
rm "$NS_STATE/stop"
```

**Immediate stop** (signal the process group, so the running `claude -p` gets it too):
```bash
kill -TERM -- "-$(ps -o pgid= -p <loop-pid> | tr -d ' ')"
```
TERM to `<loop-pid>` alone does not stop the phase in flight: `loop` waits for it to finish, and
a cron `drain` exits but leaves it running. The interrupted Issue keeps `in-progress`; remove
the label to re-offer it.

**Grounding evidence:**

```bash
# known-good: stop file present → exits with "kill switch" message, rc 0
STOPDIR=$(mktemp -d); touch "$STOPDIR/stop"
OUT="$(NIGHT_SHIFT_GH="$PROBEDIR/gh-good" NIGHT_SHIFT_RUN="$PROBEDIR/run" \
       NIGHT_SHIFT_STATE_DIR="$STOPDIR" NIGHT_SHIFT_STOP_FILE="$STOPDIR/stop" \
       NIGHT_SHIFT_MAX_POLLS=1 \
       bash scripts/night_shift_loop.sh loop 2>&1)"
# → observed: rc=0, output contains "kill switch"  ✓

# known-bad: no stop file → loop runs (exits via MAX_POLLS=1 here, not kill switch)
# NIGHT_SHIFT_SYNC=0: a drain run outside the clone must not fetch/fast-forward this checkout
RUNDIR=$(mktemp -d)
OUT2="$(NIGHT_SHIFT_SYNC=0 NIGHT_SHIFT_GH="$PROBEDIR/gh-empty" NIGHT_SHIFT_RUN="$PROBEDIR/run" \
        NIGHT_SHIFT_STATE_DIR="$RUNDIR" NIGHT_SHIFT_STOP_FILE="$RUNDIR/stop" \
        NIGHT_SHIFT_MAX_POLLS=1 NIGHT_SHIFT_SLEEP=true \
        bash scripts/night_shift_loop.sh loop 2>&1)"
# → observed: rc=0, output contains "reached MAX_POLLS=1" (not "kill switch")  ✓
```

**Grounding evidence — immediate stop, and §9's `pgrep` check** (real loop, fake executor, zero
credit; uses `$PROBEDIR` from §3):

```bash
# A slow fake executor marks start and finish, so a phase that outlives the signal shows up.
cat > "$PROBEDIR/run-slow" << 'EOF'
#!/usr/bin/env bash
case "$1" in snapshot) printf 'PR_OPEN=0\nESCALATED=0\n'; exit 0 ;; check-claude) exit 0 ;; esac
echo started >> "$MARK"; sleep 5; echo finished >> "$MARK"
EOF
chmod +x "$PROBEDIR/run-slow"

stop_probe() {  # loop|drain group|pid — signal it mid-phase, then report what survived
  local p rc=0 before after; export MARK="$PROBEDIR/mark-$1-$2"; : > "$MARK"
  set -m        # its own process group, as an interactive shell or cron gives it
  NIGHT_SHIFT_SYNC=0 NIGHT_SHIFT_NOTIFY=true NIGHT_SHIFT_SLEEP=true NIGHT_SHIFT_MAX_POLLS=1 \
    NIGHT_SHIFT_GH="$PROBEDIR/gh-good" NIGHT_SHIFT_RUN="$PROBEDIR/run-slow" \
    NIGHT_SHIFT_STATE_DIR="$(mktemp -d)" bash scripts/night_shift_loop.sh "$1" >/dev/null 2>&1 &
  p=$!; set +m; sleep 2
  before="$(pgrep -af 'night_shift_loop|claude -p' | grep -c "^$p ")"
  case "$2" in
    group) kill -TERM -- "-$(ps -o pgid= -p "$p" | tr -d ' ')" ;;
    pid)   kill -TERM "$p" ;;
  esac
  wait "$p" 2>/dev/null || rc=$?; sleep 5
  after="$(pgrep -af 'night_shift_loop|claude -p' | grep -c "^$p ")"
  echo "$1 $2: rc=$rc phase=$(paste -sd, "$MARK") pgrep=$before->$after"
}

# known-good: signal the group → the phase never finishes
stop_probe loop group
# → observed: loop group: rc=0 phase=started pgrep=1->0  ✓
stop_probe drain group
# → observed: drain group: rc=143 phase=started pgrep=1->0  ✓

# known-bad: signal the pid alone → the phase runs on to the end
stop_probe loop pid
# → observed: loop pid: rc=0 phase=started,finished pgrep=1->0  ✓
stop_probe drain pid
# → observed: drain pid: rc=143 phase=started,finished pgrep=1->0  ✓
```

---

## 6. Observe

```bash
# Current phase + attempt count for Issue N
cat "$NS_CLONE/.night-shift/$N.state"

# Live executor sessions during a run
pgrep -af 'claude -p'

# Dashboard (cross-Issue overview)
/dashboard
```

---

## 7. Quiescence & stuck tasks

The loop idles (polling every `POLL_INTERVAL` seconds) when the queue is empty. It never spins:

- **Stuck task** (executor left `in-progress`): one `Night Shift task stuck` push, then
  `select_issue` skips it. If the executor's rc is not 3 or 4, the pass also ends there, so a
  login that dies mid-run strands one Issue per poll, not the whole queue. Un-stick by human
  triage — fix the underlying issue, then `gh issue edit N --remove-label in-progress` to
  re-offer it.
- **Blocked session** (executor rc 7, pushed as `blocked`): the session said it could not finish, e.g.
  the clone's `main` has uncommitted changes. The reason is a comment on the Issue and a `blocked:`
  line in the log. The pass ends there, because the next Issue would likely hit the same thing. Fix the
  cause **before** removing `in-progress`; the same phase then runs again.
  A blocked or crashed *retry* runs again without using up another attempt: only a red `/validate`,
  or a re-plan that wrote no new plan, counts.
- **Usage limit** (executor rc 8, one `Night Shift usage limit` push per limit): nothing to do. The
  Issue goes back in the queue, and every pass logs `usage limit: no session before <time>` until the
  30 min wait is over. The next pass then tries the same phase again, and waits again if the limit still
  holds. To try sooner, `rm "$NS_CLONE/.night-shift/usage-limit"`. To change the wait, set
  `NIGHT_SHIFT_LIMIT_WAIT` (seconds).

  **Grounding evidence** (fake `gh` and executor from §3, zero credit):
  ```bash
  LIMDIR=$(mktemp -d); echo $(( $(date +%s) + 600 )) > "$LIMDIR/usage-limit"
  limit_probe() {
    NIGHT_SHIFT_SYNC=0 NIGHT_SHIFT_GH="$PROBEDIR/gh-good" NIGHT_SHIFT_RUN="$PROBEDIR/run" \
      NIGHT_SHIFT_STATE_DIR="$LIMDIR" bash scripts/night_shift_loop.sh drain > "$LIMDIR/out" 2>&1
    echo "rc=$? dispatched=$(grep -c 'dispatch: #62' "$LIMDIR/out") waiting=$(grep -c 'usage limit: no session before' "$LIMDIR/out")"
  }
  limit_probe                                  # known-bad: the wait is not over
  # → observed: rc=0 dispatched=0 waiting=1  ✓
  rm "$LIMDIR/usage-limit"; limit_probe        # known-good: the file is gone
  # → observed: rc=0 dispatched=1 waiting=0  ✓
  ```
- **Escalated task** (carries the `ESCALATED` marker + no `in-progress`, no open PR): also
  excluded by the terminal check. Clear via `loop_state.sh` + relabel `ready-for-agent` to
  re-try after human intervention.
- **Runaway cap** (executor exited rc 3): same as stuck, logged and pushed as `capped` — Issue
  keeps `in-progress`, loop skips it indefinitely.
- **Spawner refused** (`spawner: REFUSED` in the log, one push per streak): `claude` is missing,
  below the floor or signed out. Nothing is claimed; the next tick after `check-claude` passes resumes.
- **Sync refused** (`sync: REFUSED` in the log, one push per streak): the whole queue waits —
  a clone that cannot fast-forward `main` never dispatches (§4 Self-sync). Put the clone back on
  a clean `main` that fast-forwards; the next tick syncs and resumes.

---

## 8. Concurrency guard

v1 is intentionally serial. Setting `NIGHT_SHIFT_CONCURRENCY` above 1 is reserved for a
future graduation and exits non-zero immediately.

**Grounding evidence:**

```bash
# known-bad: CONCURRENCY=2 → exits non-zero + "serial only"
RC=0; OUT="$(NIGHT_SHIFT_CONCURRENCY=2 bash scripts/night_shift_loop.sh loop 2>&1)" || RC=$?
# → observed: rc=2, output contains "serial only in v1 (concurrency=2 …)"  ✓

# known-good: CONCURRENCY=1 (default) → no "serial only" error
# NIGHT_SHIFT_SYNC=0: a drain run outside the clone must not fetch/fast-forward this checkout
RC=0; OUT="$(NIGHT_SHIFT_SYNC=0 NIGHT_SHIFT_CONCURRENCY=1 NIGHT_SHIFT_MAX_POLLS=1 NIGHT_SHIFT_SLEEP=true \
             NIGHT_SHIFT_GH="$PROBEDIR/gh-empty" NIGHT_SHIFT_RUN="$PROBEDIR/run" \
             NIGHT_SHIFT_STATE_DIR="$(mktemp -d)" \
             bash scripts/night_shift_loop.sh loop 2>&1)" || RC=$?
# → observed: rc=0, output contains "reached MAX_POLLS=1" (no "serial only")  ✓
```

---

## 9. Teardown

The dedicated clone can stay for reuse. When done for a session:

1. Engage the kill switch: `touch "$NS_CLONE/.night-shift/stop"`
2. Wait for any in-flight task to finish (or signal the process group, §5 Immediate stop).
3. Confirm stopped: `pgrep -af 'night_shift_loop|claude -p'` should be empty (grounded in §5).
4. Optionally clear the stop file for next session: `rm "$NS_CLONE/.night-shift/stop"`
