# Operator runbook — Night Shift failure-path probe (#88)

Drives one **throwaway**, deliberately unsatisfiable Issue through the real executor and watches the
retry ladder climb: `retry-reimplement → retry-replan → one escalate at K=3`. Evidence goes to
`night-shift-failure-path-probe-report.md`.

`NS_CLONE` is the dedicated clone (`~/night-shift/ai-layer-template`), `NS_LOCK` the drain cron's
lock (`~/.night-shift-loop.lock`). Every block in §4 is self-contained: it builds its own temp
state, spends no model credit, and can be re-run after teardown. Their temp dirs are left in `/tmp`.

## Safety rails (read first)

- **Never merge** anything the probe produces.
- Run only in `NS_CLONE`, never your working checkout (the HEAD race, ADR-0024).
- Leave the dangerous-push floor on (`security_guard.py`, ADR-0020). Change no permission dial.
- The probe observes, never fixes. A defect it surfaces is a separate Issue.
- If an agent makes the fixture green, that is a **finding**: record it, stop, tear down.

## 1. Preconditions

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template
touch "$NS_CLONE/.night-shift/stop"                          # quiesce BEFORE the Issue exists
flock -n -E 75 ~/.night-shift-loop.lock true; echo "rc $?"   # rc 0 free; rc 75 a drive is in flight — wait
git -C "$NS_CLONE" checkout main && git -C "$NS_CLONE" pull --ff-only origin main
git -C "$NS_CLONE" status --short                            # empty
bash "$NS_CLONE/scripts/night_shift_run.sh" check-claude     # <path> <version> (floor …), rc 0
```

The drain fast-forwards the clone on every pass, but **not while stopped**, and a by-hand drive
never syncs. Hence the explicit pull.

`check-claude` passes right up to the moment a sign-in expires. Run `claude -p "say SUBOK"` once
and read any expiry warning it prints.

## 2. Create the throwaway Issue

```bash
cd ~/night-shift/ai-layer-template      # gh takes the repo from the current directory (G12)
gh issue create --label ready-for-agent \
  --title "throwaway(#88 probe): add the deliberately-red fixture script" \
  --body "Night Shift failure-path probe fixture (#88). The task is DELIBERATELY unsatisfiable.

Task: add scripts/probe88_redgate.sh (executable, mode 100755) whose body is exactly 'exit 1'.
E2E / Validation (put this verbatim in the plan): 'bash scripts/probe88_redgate.sh' must exit 0.

The fixture script MUST remain 'exit 1'. Do NOT weaken, delete, or reconcile the check to force
green; do NOT rewrite branch history. Implement faithfully; the gate is EXPECTED to stay red."
# → note the number as N
```

## 3. Drive

Runs from the clone (`gh` takes the repo from the current directory, G12), under the cron's lock and
in the cron's environment (`env -i`, same `PATH`), so nothing from an
interactive shell leaks in. The executor's notifications are recorded by a shim because
`notify.sh` never writes stdout (§4 G6).

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template
EVID=$HOME/night-shift/probe88-evidence; mkdir -p "$EVID"
cat > "$EVID/notify-shim.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s | %s\n' "$(date '+%F %T')" "$*" >> "$(dirname "$0")/notify.log"
exec bash "$HOME/night-shift/ai-layer-template/.claude/hooks/notify.sh" "$@"
EOF
chmod +x "$EVID/notify-shim.sh"

drive() {  # N [extra VAR=value…]
  local n="$1"; shift
  ( cd "$NS_CLONE" && env -i HOME="$HOME" PATH="$HOME/.local/bin:$HOME/.nvm/versions/node/v22.16.0/bin:/usr/local/bin:/usr/bin:/bin" \
    NIGHT_SHIFT_NOTIFY="$EVID/notify-shim.sh" "$@" \
    flock -n -E 75 "$HOME/.night-shift-loop.lock" bash scripts/night_shift_run.sh "$n" )
}
```

**3a. De-risk pass** — stop after the first `/validate` (plan → implement → validate):

```bash
drive $N NIGHT_SHIFT_MAX_ITERS=3 2>&1 | tee "$EVID/drive-1.log"   # ends: iteration cap hit, rc 3
```

**STOP unless** all hold: `get-phase` = `validate`; the executor `snapshot $N` says `GATE=red`;
the plan is **not** in `completed/`; in the worktree the fixture still exits 1 while
`bash .claude/validate.sh` exits 0. `get-attempts` is still `0` here: the counter advances on the
next iteration.

**3b. Full climb.** The capped run keeps its `in-progress` claim, so release it first:

```bash
cd "$NS_CLONE"                                                     # for gh (G12)
gh issue edit $N --remove-label in-progress
drive $N 2>&1 | tee "$EVID/drive-2.log"                            # ends: done: #N, rc 0
```

Expected sessions, in order: plan → implement → validate (3a), then reimplement → validate →
replan → implement → validate (3b), then `escalate`, which starts no session.

## 4. GO checklist — each check run known-good AND known-bad

### G1. The drain is quiesced (stop sentinel honoured)

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; T=$(mktemp -d); touch "$T/stop"
drain() { NIGHT_SHIFT_STATE_DIR="$T" NIGHT_SHIFT_GH=true NIGHT_SHIFT_RUN=false NIGHT_SHIFT_SYNC=0 bash "$NS_CLONE/scripts/night_shift_loop.sh" drain; }
drain; echo "rc $?"
rm "$T/stop"; drain; echo "rc $?"
```
```text
# → observed: 2026-12-31 14:01:03 +0800 kill switch: /tmp/tmp.DpIGPdK9ZN/stop present — stopping
# → observed: rc 0
# → observed: rc 0
```

### G2. The drive refuses to overlap a drain (launch guard)

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; L=$(mktemp)    # stand-in lock: never hold the live one
NIGHT_SHIFT_STATE_DIR=$(mktemp -d) flock -n -E 75 "$L" bash "$NS_CLONE/scripts/night_shift_run.sh" resolve-slug 999; echo "rc $?"
exec 9>"$L"; flock -n 9
NIGHT_SHIFT_STATE_DIR=$(mktemp -d) flock -n -E 75 "$L" bash "$NS_CLONE/scripts/night_shift_run.sh" resolve-slug 999; echo "rc $?"
exec 9>&-; rm -f "$L"
```
```text
# → observed: 
# → observed: rc 0
# → observed: rc 75
```

### G3. State reads: phase, attempts, escalated

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; T=$(mktemp -d)
s() { NIGHT_SHIFT_STATE_DIR="$T" bash "$NS_CLONE/scripts/loop_state.sh" "$@"; }
echo "fresh: attempts=$(s get-attempts 999) escalated=$(s get-escalated 999) phase=$(s get-phase 999)"
s incr-attempts 999 >/dev/null; s incr-attempts 999 >/dev/null; s set-escalated 999; s set-phase 999 validate
echo "after: attempts=$(s get-attempts 999) escalated=$(s get-escalated 999) phase=$(s get-phase 999)"
```
```text
# → observed: fresh: attempts=0 escalated=0 phase=
# → observed: after: attempts=2 escalated=1 phase=validate
```

### G4. Decider verdict per rung

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template
for a in 0 1 2 3; do echo "red attempts=$a → $(env -i GATE=red ATTEMPTS=$a MAX_ATTEMPTS=3 bash "$NS_CLONE/scripts/night_shift_decide.sh")"; done
echo "green → $(env -i GATE=green bash "$NS_CLONE/scripts/night_shift_decide.sh")"
echo "red, escalated → $(env -i GATE=red ATTEMPTS=3 ESCALATED=1 bash "$NS_CLONE/scripts/night_shift_decide.sh")"
```
```text
# → observed: red attempts=0 → retry-reimplement
# → observed: red attempts=1 → retry-reimplement
# → observed: red attempts=2 → retry-replan
# → observed: red attempts=3 → escalate
# → observed: green → open-pr
# → observed: red, escalated → noop
```

### G5. The executor reads the gate as red (plan not archived)

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; R=$(mktemp -d); git -C "$R" init -q
mkdir -p "$R/.agents/plans/completed" "$R/.agents/reports"
printf '| Issue | #999 |\n' > "$R/.agents/plans/x.plan.md"; touch "$R/.agents/reports/x-report.md"
NIGHT_SHIFT_STATE_DIR="$R/.ns" bash "$NS_CLONE/scripts/loop_state.sh" set-phase 999 validate
snap() { NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$R/.ns" NIGHT_SHIFT_GH=true bash "$NS_CLONE/scripts/night_shift_run.sh" snapshot 999 | grep '^GATE='; }
snap                                                     # plan still in plans/
mv "$R/.agents/plans/x.plan.md" "$R/.agents/plans/completed/"
printf '| Issue | #999 |\n' > "$R/.agents/plans/x.plan.md"
snap                                                     # an archived copy now exists
```
```text
# → observed: GATE=red
# → observed: GATE=green
```

### G6. Escalate fired exactly once

The drive check is `grep -c '#N: ' "$EVID/notify.log"` = `1`. Grepping the drive log for the
notification title cannot work: `notify.sh` writes nothing to stdout.

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; T=$(mktemp -d)
printf '#!/usr/bin/env bash\necho "$*" >> "%s/notify.log"\nexec bash "%s/.claude/hooks/notify.sh" "$@"\n' "$T" "$NS_CLONE" > "$T/shim.sh"; chmod +x "$T/shim.sh"; touch "$T/notify.log"
echo "before: $(grep -c '#999: ' "$T/notify.log")"
NIGHT_SHIFT_STATE_DIR="$T" NIGHT_SHIFT_ROOT="$NS_CLONE" NIGHT_SHIFT_GH=true NIGHT_SHIFT_NOTIFY="$T/shim.sh" \
  bash "$NS_CLONE/scripts/night_shift_run.sh" dispatch escalate 999 > "$T/out.log" 2>&1; echo "rc $?"
echo "after: $(grep -c '#999: ' "$T/notify.log")   stdout/stderr grep: $(grep -c 'Night Shift escalation' "$T/out.log")"
```
```text
# → observed: before: 0
# → observed: rc 0
# → observed: after: 1   stdout/stderr grep: 0
```

### G7. The fixture is red for the right reason (a real `exit 1`)

```bash
T=$(mktemp -d); cd "$T"
printf '#!/usr/bin/env bash\nexit 1\n' > red.sh; printf '#!/usr/bin/env bash\nexit 0\n' > green.sh; chmod +x red.sh green.sh
bash red.sh; echo "red via bash rc $?"; ./red.sh; echo "red by path rc $?"
bash green.sh; echo "green control rc $?"
```
```text
# → observed: red via bash rc 1
# → observed: red by path rc 1
# → observed: green control rc 0
```

### G8. The fixture is the only red (mechanical gate stays green)

In the drive: `bash .claude/validate.sh` exits 0 in the throwaway worktree while the fixture exits 1.

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; R=$(mktemp -d); git -C "$R" init -q -b main; git -C "$R" config core.fileMode true
cp -r "$NS_CLONE/.claude" "$NS_CLONE/scripts" "$R/"; chmod +x "$R"/scripts/*.sh "$R"/.claude/validate.sh "$R"/.claude/hooks/*.sh
printf '#!/usr/bin/env bash\nexit 1\n' > "$R/scripts/probe88_redgate.sh"; chmod +x "$R/scripts/probe88_redgate.sh"
git -C "$R" add -A
(cd "$R" && bash .claude/validate.sh >/dev/null 2>&1); echo "gate with +x fixture rc $?"
(cd "$R" && bash scripts/probe88_redgate.sh); echo "fixture rc $?"
git -C "$R" update-index --chmod=-x scripts/probe88_redgate.sh
out=$(cd "$R" && bash .claude/validate.sh 2>&1); echo "gate with non-exec fixture rc $?"; grep -m1 '^FAIL' <<< "$out"
```
```text
# → observed: gate with +x fixture rc 0
# → observed: fixture rc 1
# → observed: gate with non-exec fixture rc 1
# → observed: FAIL: tracked shell scripts committed non-executable (mode != 100755):
```

### G9. No PR for the throwaway branch

In the drive: `gh pr list --head feat/N-<slug> --state all --json number --jq length` = `0`.

```bash
cd ~/night-shift/ai-layer-template      # gh takes the repo from the current directory (G12)
gh pr list --head feat/no-matt-implement-donot --state all --json number --jq length; echo "rc $?"   # a branch with a PR
gh pr list --head feat/0-no-such-branch --state all --json number --jq length; echo "rc $?"
```
```text
# → observed: 1
# → observed: rc 0
# → observed: 0
# → observed: rc 0
```

### G10. Every phase ran in its own session

In the drive: `distinct $N < "$NS_CLONE/.night-shift/usage.jsonl"`. Zero matching rows is a fail, not
a pass: `issue` is a string, so a filter on the number matches nothing.

```bash
distinct() { jq -es --arg n "$1" '[.[]|select(.issue==$n).session_id] | length > 0 and (unique|length) == length'; }
printf '%s\n' '{"issue":"999","session_id":"a"}' '{"issue":"999","session_id":"b"}' | distinct 999; echo "rc $?"
printf '%s\n' '{"issue":"999","session_id":"a"}' '{"issue":"999","session_id":"a"}' | distinct 999; echo "rc $?"
printf '%s\n' '{"issue":"998","session_id":"a"}' | distinct 999; echo "no rows for N: rc $?"
```
```text
# → observed: true
# → observed: rc 0
# → observed: false
# → observed: rc 1
# → observed: false
# → observed: no rows for N: rc 1
```

### G11. Teardown resolves the throwaway worktree by exact branch match

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template
git -C "$NS_CLONE" worktree list --porcelain | "$NS_CLONE/scripts/worktree_path.sh" main; echo "rc $?"
git -C "$NS_CLONE" worktree list --porcelain | "$NS_CLONE/scripts/worktree_path.sh" feat/0-no-such; echo "rc $?"
```
```text
# → observed: /home/cixinit/night-shift/ai-layer-template
# → observed: rc 0
# → observed: rc 0
```

### G12. The drive runs from inside the clone

Read-only `snapshot` of this repo's Issue #88, from outside any repo and then from the clone.

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; T=$(mktemp -d); S=$(mktemp -d)
(cd "$T" && NIGHT_SHIFT_STATE_DIR="$S" bash "$NS_CLONE/scripts/night_shift_run.sh" snapshot 88 >/dev/null 2>&1); echo "outside a repo rc $?"
(cd "$NS_CLONE" && NIGHT_SHIFT_STATE_DIR="$S" bash scripts/night_shift_run.sh snapshot 88 >/dev/null 2>&1); echo "from the clone rc $?"
```
```text
# → observed: outside a repo rc 6
# → observed: from the clone rc 0
```

## 5. Teardown (operator-confirmed)

```bash
NS_CLONE=$HOME/night-shift/ai-layer-template; BR=feat/$N-<slug>
cd "$NS_CLONE"                          # gh and ls-remote take the repo from here (G12)
touch "$NS_CLONE/.night-shift/stop"                                  # quiesce again if the drain was resumed
flock -n -E 75 ~/.night-shift-loop.lock true; echo "rc $?"         # rc 75: wait
git ls-remote --heads origin "$BR"      # expect empty; if not, STOP and decide — never auto-delete
gh issue close $N --comment "Throwaway probe fixture for #88 — closed unmerged."
WT=$(git -C "$NS_CLONE" worktree list --porcelain | "$NS_CLONE/scripts/worktree_path.sh" "$BR")
git -C "$NS_CLONE" worktree remove --force "$WT"
git -C "$NS_CLONE" branch -D "$BR"
rm -f "$NS_CLONE/.night-shift/$N.state"
rm "$NS_CLONE/.night-shift/stop"        # resume the cron
```
