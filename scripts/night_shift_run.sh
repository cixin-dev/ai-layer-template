#!/usr/bin/env bash
# night_shift_run.sh — the Night Shift thin executor.
#
# Drives one `ready-for-agent` Issue through Plan → Implement → Validate with no human
# between phases. It carries NO loop logic: every "what next" comes from the pure
# decider (scripts/night_shift_decide.sh, ADR-0023). This script only knows HOW
# to perform each action — never WHETHER. Each phase runs in a fresh, isolated
# session: a separate `claude -p "/<phase>"` subprocess (ADR-0024).
#
# Substrate (ADR-0024): phase sessions run on the operator's claude.ai
# subscription (~/.claude/.credentials.json); the host must NOT export an
# ANTHROPIC_API_KEY (it would take precedence over the login). The executor runs
# in a dedicated Night Shift clone, resolving the HEAD race (CLAUDE.md).
#
# Usage:
#   night_shift_run.sh <issue-number>          # drive the Issue (claim → loop)
#   night_shift_run.sh snapshot <N>            # print the decider env snapshot
#   night_shift_run.sh resolve-slug <N>        # print the resolved plan slug
#   night_shift_run.sh dispatch <decision> <N> # perform one decision's action
#   night_shift_run.sh report <N> <text>       # a phase session says it cannot finish (rc 7)
#
# Externals are dependency-injected (so the seams test offline):
#   NIGHT_SHIFT_CLAUDE  (default: ~/.claude/local/claude if present, else claude)  phase-session spawner
#   NIGHT_SHIFT_CLAUDE_MIN (default: 2.1.83)  spawner version floor (spike Probe B prerequisite)
#   NIGHT_SHIFT_GH      (default: gh)       Issue labels / PR state / claim
#   NIGHT_SHIFT_ROOT    (default: repo root) the clone's main checkout
#   NIGHT_SHIFT_STATE_DIR (default: $ROOT/.night-shift)  loop_state store
#   NIGHT_SHIFT_TRIGGER_LABEL (default: ready-for-agent) the trigger label; #63 decided it stays `ready-for-agent` — ADR-0025
#   NIGHT_SHIFT_CLAIM_LABEL   (default: in-progress)     claim label
#   NIGHT_SHIFT_MAX_ITERS     (default: 3*K+6 = 15)      runaway safety cap; K = NIGHT_SHIFT_MAX_ATTEMPTS
#   NIGHT_SHIFT_LIMIT_WAIT    (default: 1800)            seconds the loop waits after a usage limit
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# The spawner the SCRIPT resolves, never the shell's alias: a ~/.bashrc alias hid a
# root-owned npm-global 1.0.8 on PATH behind ~/.claude/local/claude 2.1.269, and
# aliases are invisible to scripts and cron. Prefer the local install, then assert
# the floor before every spawn (retroactive: claude-path-floor).
if [ -n "${NIGHT_SHIFT_CLAUDE:-}" ]; then CLAUDE="$NIGHT_SHIFT_CLAUDE"
elif [ -x "${HOME:-}/.claude/local/claude" ]; then CLAUDE="$HOME/.claude/local/claude"
else CLAUDE="claude"; fi
CLAUDE_MIN="${NIGHT_SHIFT_CLAUDE_MIN:-2.1.83}"
GH="${NIGHT_SHIFT_GH:-gh}"
NOTIFY="${NIGHT_SHIFT_NOTIFY:-$SCRIPT_DIR/../.claude/hooks/notify.sh}"
ROOT="${NIGHT_SHIFT_ROOT:-$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || pwd)}"
TRIGGER_LABEL="${NIGHT_SHIFT_TRIGGER_LABEL:-ready-for-agent}"
CLAIM_LABEL="${NIGHT_SHIFT_CLAIM_LABEL:-in-progress}"
MAX_ATTEMPTS_K="${NIGHT_SHIFT_MAX_ATTEMPTS:-3}"  # mirrors decider default K; executor is source of truth
# Worst-case ladder: plan+impl+val + (reimpl+val)×K-2 + (replan+impl+val) + noop = 3*K+6
MAX_ITERS="${NIGHT_SHIFT_MAX_ITERS:-$(( 3 * MAX_ATTEMPTS_K + 6 ))}"
DECIDER="$SCRIPT_DIR/night_shift_decide.sh"
STORE="$SCRIPT_DIR/loop_state.sh"

# State store shared with loop_state.sh; pin it to the clone root so every phase
# writes to one place regardless of the dispatch cwd.
export NIGHT_SHIFT_STATE_DIR="${NIGHT_SHIFT_STATE_DIR:-$ROOT/.night-shift}"
LIMIT_WAIT="${NIGHT_SHIFT_LIMIT_WAIT:-1800}"
LIMIT_MARK="$NIGHT_SHIFT_STATE_DIR/usage-limit"   # epoch before which the loop starts no session

# --- gh helpers --------------------------------------------------------------
# A read that fails is "unknown" (exit 6), never "no label" or "no PR": read as "no PR", a
# finished task would get another paid /validate.
_gh_read() {  # gh args… → stdout, or exit 6
  "$GH" "$@" || { echo "night_shift_run.sh: 'gh $1 $2' failed — GitHub state unknown, nothing dispatched" >&2; exit 6; }
}
_has_label() {  # N label → exit 0 if present
  local labels
  labels="$(_gh_read issue view "$1" --json labels --jq '.labels[].name')" || exit 6
  grep -Fxq -- "$2" <<< "$labels"
}
_pr_open() {  # branch → exit 0 if an open PR exists for the branch
  local out
  out="$(_gh_read pr list --head "$1" --state open --json number)" || exit 6
  [ -n "$out" ] && [ "$out" != "[]" ]
}

# --- slug / branch / worktree resolution -------------------------------------
# Branch is authoritative once /implement has run; the draft marker covers the
# narrow post-plan/pre-implement window before a branch exists.
resolve_slug() {  # N → slug ("" if unresolved)
  local n="$1" b f
  # `|| true`: a non-git ROOT makes `git` exit 128, which pipefail would
  # propagate and set -e would treat as fatal. An unresolved slug is not an error.
  b="$(git -C "$ROOT" branch --list "feat/${n}-*" 2>/dev/null | head -1 | sed 's/^[*+ ]*//' || true)"
  if [ -n "$b" ]; then
    printf '%s\n' "${b#feat/${n}-}"
    return 0
  fi
  for f in "$ROOT"/.agents/plans/*.plan.md; do
    [ -e "$f" ] || continue
    if grep -qE "^\| Issue \| #${n} \|" "$f"; then
      basename "$f" .plan.md
      return 0
    fi
  done
  printf '\n'
}

worktree_path() {  # branch → path ("" if no worktree checked out at it)
  git -C "$ROOT" worktree list --porcelain 2>/dev/null \
    | bash "$SCRIPT_DIR/worktree_path.sh" "$1" || true
}

# Where this task's durable artifacts live: the worktree once it exists, else ROOT.
_artifact_root() {  # branch → dir
  local wt=""
  [ -n "$1" ] && wt="$(worktree_path "$1")"
  if [ -n "$wt" ]; then printf '%s\n' "$wt"; else printf '%s\n' "$ROOT"; fi
}

# --- snapshot: durable artifact state → the decider's env vars ----------------
gather_snapshot() {  # N → KEY=value lines
  local n="$1" slug branch root
  slug="$(resolve_slug "$n")"
  branch=""; [ -n "$slug" ] && branch="feat/${n}-${slug}"
  root="$(_artifact_root "$branch")"

  local issue_ready=0 plan_present=0 report_present=0 gate=unrun pr_open=0
  local phase escalated attempts
  phase="$(bash "$STORE" get-phase "$n")"
  escalated="$(bash "$STORE" get-escalated "$n")"
  attempts="$(bash "$STORE" get-attempts "$n")"

  _has_label "$n" "$TRIGGER_LABEL" && issue_ready=1
  if [ -n "$slug" ]; then
    if [ -f "$root/.agents/plans/${slug}.plan.md" ] \
       || [ -f "$root/.agents/plans/completed/${slug}.plan.md" ]; then
      plan_present=1
    fi
    # After a re-plan the report still describes the old plan: /implement has to run first.
    [ "$phase" != "plan" ] && [ -f "$root/.agents/reports/${slug}-report.md" ] && report_present=1
    if [ -f "$root/.agents/plans/completed/${slug}.plan.md" ]; then
      gate=green
    elif [ "$phase" = "validate" ] && [ "$report_present" = "1" ] && [ "$escalated" != "1" ]; then
      gate=red
    fi
  fi
  [ -n "$branch" ] && _pr_open "$branch" && pr_open=1

  printf 'ISSUE_READY=%s\n'    "$issue_ready"
  printf 'PLAN_PRESENT=%s\n'   "$plan_present"
  printf 'REPORT_PRESENT=%s\n' "$report_present"
  printf 'GATE=%s\n'           "$gate"
  printf 'PR_OPEN=%s\n'        "$pr_open"
  printf 'ESCALATED=%s\n'      "$escalated"
  printf 'ATTEMPTS=%s\n'       "$attempts"
}

# --- spawner floor: refuse a stale/unrunnable binary BEFORE any phase spawns (rc 5) ---
_claude_path_ver() {  # → "<path> <version>" on stdout, or exit 5
  local path ver remedy="export NIGHT_SHIFT_CLAUDE=<path to claude >= $CLAUDE_MIN>"
  path="$(command -v "$CLAUDE" 2>/dev/null)" \
    || { echo "night_shift_run.sh: spawner '$CLAUDE' not found — $remedy" >&2; exit 5; }
  ver="$("$path" --version 2>/dev/null | awk 'NR==1{print $1}' || true)"  # pipefail-safe: a broken binary lands below
  if [ -z "$ver" ] || [ "$(printf '%s\n%s\n' "$CLAUDE_MIN" "$ver" | sort -V | head -1)" != "$CLAUDE_MIN" ]; then
    echo "night_shift_run.sh: claude at $path is ${ver:-unrunnable}, below floor $CLAUDE_MIN — scripts and cron resolve PATH, not your shell alias; $remedy" >&2
    exit 5
  fi
  printf '%s %s\n' "$path" "$ver"
}
check_claude() {  # what the script will exec, whether it clears the floor, and whether it is signed in
  local pv; pv="$(_claude_path_ver)" || exit $?
  "${pv% *}" auth status >/dev/null 2>&1 < /dev/null \
    || { echo "night_shift_run.sh: ${pv% *} is not signed in — run '${pv% *} auth login' as this user" >&2; exit 5; }
  printf '%s (floor %s)\n' "$pv" "$CLAUDE_MIN"
}
# --- dispatch: perform exactly the action the decider chose ------------------
# Blocking. The return of each phase IS the phase-complete event. Each phase runs
# in a fresh `claude -p` session (stdin /dev/null avoids the interactive wait).
# The executor adds NO push/PR/notify of its own — /validate Phase 5 owns those.
claude_run() {  # dir cmd N [note for the session]
  _claude_path_ver >/dev/null
  local out why rc=0 t0=$SECONDS blocked="$NIGHT_SHIFT_STATE_DIR/$3.blocked"
  # The PR is the human gate, so deny the usual merge command. Not a full boundary: `gh -R … pr
  # merge` and `gh api` still get through.
  local args=(-p "$2" --output-format json --disallowedTools "Bash(gh pr merge *)"
              --allowedTools "Bash($SCRIPT_DIR/night_shift_run.sh report *)"
              --append-system-prompt "$(_unattended_note "$3")${4:+$'\n\n'$4}")
  # Pinned so the operator's /model default does not move the later phases. /plan takes its model
  # from the frontmatter of .claude/commands/plan.md.
  case "$2" in "/plan "*) ;; *) args+=(--model sonnet) ;; esac
  rm -f "$blocked"   # only this session's report counts
  out="$(cd "$1" && "$CLAUDE" "${args[@]}" < /dev/null)" || rc=$?
  jq -r '.earlier_results[]?, .result // empty' <<< "$out" 2>/dev/null || printf '%s\n' "$out"
  _log_usage "$3" "${2%% *}" "$rc" "$((SECONDS - t0))" "$out"
  # Do not rely on the exit code alone: a failed session can also say so only in its result.
  [ "$rc" -eq 0 ] && jq -e '.is_error == true' <<< "$out" >/dev/null 2>&1 && rc=1
  # Blocked → non-zero, so dispatch stops before it records the phase: a blocked /validate must not
  # read as a red gate. Not rc 4: what blocks one session (a dirty main) would block the next Issue's.
  if [ -f "$blocked" ]; then
    why="$(cat "$blocked")"; rm -f "$blocked"; rc=7
    echo "blocked: #$3 at ${2%% *} — $why" >&2
    "$GH" issue comment "$3" --body "Night Shift stopped at ${2%% *}: $why" >/dev/null \
      || echo "blocked: the reason could not be posted on #$3" >&2
  elif [ "$rc" -ne 0 ] && _is_usage_limit "$out"; then
    rc=8
    _usage_limited "$3" "$out"
  else
    rm -f "$LIMIT_MARK"
  fi
  return "$rc"
}

# `api_error` is what claude 2.1.358 prints but is not documented; the message is. A temporary 429 has
# neither, and stays an ordinary failure.
_is_usage_limit() {  # json
  jq -e '.is_error == true and (.api_error == "usage_limit_reached"
         or ((.result // "") | test("^You.ve hit your .*limit")))' <<< "$1" >/dev/null 2>&1
}
# Nothing is wrong with the Issue, so drop the claim: the loop picks it up again, at the same phase,
# after a fixed wait. Fixed, because a spend limit can come without a reset time, and a try that is too
# early costs nothing. Push once per limit: a session that spent nothing hit the one already pushed.
_usage_limited() {  # N json
  if [ ! -f "$LIMIT_MARK" ] || jq -e '(.total_cost_usd // 0) > 0' <<< "$2" >/dev/null 2>&1; then
    "$NOTIFY" fail "Night Shift usage limit" "#$1: $(jq -r '.result' <<< "$2" | head -n 1) — back in the queue, retried every $((LIMIT_WAIT / 60)) min" || true
  fi
  echo $(( $(date +%s) + LIMIT_WAIT )) > "$LIMIT_MARK"
  _release "$1"
}

# The one way out for a phase that cannot be finished: nobody answers a headless session. The last
# sentence keeps red gates on the retry ladder: without it, a real /validate reported a plan that
# contradicts itself as blocked, and the re-plan that could fix it never ran.
_unattended_note() {  # N
  printf '%s' "This session runs unattended and nobody will answer during it. If the task or its environment is broken so that this phase cannot be finished, including where a step says to stop or to ask the user, run this once and end your turn: $SCRIPT_DIR/night_shift_run.sh report $1 \"<what is broken, in one sentence>\". The text is posted on the GitHub Issue: never include a secret value or file contents. A failing check or a red gate is never this case, whatever its cause: finish the phase and list what fails, because the Night Shift retries it."
}
report_blocked() {  # N text → picked up by claude_run when the session ends
  case "$1" in *[!0-9]*) usage; exit 2 ;; esac
  mkdir -p "$NIGHT_SHIFT_STATE_DIR"
  printf '%s\n' "$2" > "$NIGHT_SHIFT_STATE_DIR/$1.blocked"
  echo "Recorded. Nobody will answer during this run, so end your turn."
}

# One line per session: phase, time, cost, tokens. `modelUsage` counts sub-agents; `usage` does not.
_log_usage() {  # N phase rc seconds json
  local json="$5"; [ -n "$json" ] || json='{}'
  mkdir -p "$NIGHT_SHIFT_STATE_DIR"
  jq -c --arg n "$1" --arg phase "$2" --argjson rc "$3" --argjson s "$4" \
    '{at: (now | todate), issue: $n, phase: $phase, rc: $rc, seconds: $s, is_error,
      turns: .num_turns, cost_usd: .total_cost_usd, models: .modelUsage, session_id}' \
    <<< "$json" >> "$NIGHT_SHIFT_STATE_DIR/usage.jsonl" 2>/dev/null \
    || echo "usage: no record for #$1 $2 (jq missing, or the output was not JSON)" >&2
}

# The plan path inside a checkout, preferring the archived copy once it exists
# (so open-pr's re-validate hands /validate the completed/ path, not a stale one).
_plan_path_in() {  # dir slug
  if [ -f "$1/.agents/plans/completed/${2}.plan.md" ]; then
    printf '%s\n' "$1/.agents/plans/completed/${2}.plan.md"
  else
    printf '%s\n' "$1/.agents/plans/${2}.plan.md"
  fi
}

# A retry is a fresh session running the same command, and a red /validate leaves nothing in the
# worktree. So hand it that session's text. Capped: one argument may not exceed 128 KiB.
_retry_note() {  # N → the note, or "" on a first attempt
  [ "$(bash "$STORE" get-attempts "$1")" -gt 0 ] || return 0
  printf '%s\n\n' "This is a Night Shift retry: an earlier /validate on this branch left the gate red, so the work is not finished even where the plan or the report says it is. Work from what that session reported:"
  tail -c 20000 "$(bash "$STORE" verdict-file "$1")" 2>/dev/null || true
}

_sum() { cksum < "$1" 2>/dev/null || true; }  # file → checksum ("" if missing)

# /implement does not commit a plan that is already tracked, so a rewritten one is committed here.
# Only on the task's own branch: without a worktree, `dir` is the clone's main checkout.
_commit_replan() {  # dir branch plan-path
  if [ "$(git -C "$1" branch --show-current 2>/dev/null)" != "$2" ]; then
    echo "re-plan: $1 is not on $2 — $3 left uncommitted" >&2
    return 0
  fi
  git -C "$1" add -- "$3"
  git -C "$1" diff --cached --quiet -- "$3" \
    || git -C "$1" commit -q -m "docs(plan): re-plan $(basename "$3" .plan.md)" -- "$3"
}

dispatch() {  # decision N
  local decision="$1" n="$2" slug branch dir pp before after
  slug="$(resolve_slug "$n")"
  branch=""; [ -n "$slug" ] && branch="feat/${n}-${slug}"
  case "$decision" in
    run-plan)
      claude_run "$(_artifact_root "$branch")" "/plan ${n}" "$n"
      bash "$STORE" set-phase "$n" plan
      ;;
    retry-replan)
      # In the worktree, onto the file the next /implement is given.
      dir="$(_artifact_root "$branch")"
      pp="$(_plan_path_in "$dir" "$slug")"
      before="$(_sum "$pp")"
      claude_run "$dir" "/plan ${n}" "$n" "$(_retry_note "$n")

Write the new plan to this same file, because the next /implement is given its path: $pp"
      after="$(_sum "$pp")"
      # No new plan there → count a failed attempt and leave the phase at `validate`: the gate still
      # reads red, so the decider moves on instead of paying for another /implement of the old plan.
      if [ -z "$after" ] || [ "$after" = "$before" ]; then
        bash "$STORE" incr-attempts "$n" >/dev/null
        echo "re-plan: #$n wrote no new plan to $pp — counted as a failed attempt" >&2
        return 0
      fi
      _commit_replan "$dir" "$branch" "$pp"
      bash "$STORE" set-phase "$n" plan
      ;;
    run-implement|retry-reimplement)
      # run-implement: ROOT before worktree exists; retry-reimplement: worktree.
      dir="$(_artifact_root "$branch")"
      pp="$(_plan_path_in "$dir" "$slug")"
      claude_run "$dir" "/implement ${pp}" "$n" "$(_retry_note "$n")"
      bash "$STORE" set-phase "$n" implement
      ;;
    run-validate)
      # The worktree once it exists (same root gather_snapshot reads), else the clone.
      dir="$(_artifact_root "$branch")"
      pp="$(_plan_path_in "$dir" "$slug")"
      claude_run "$dir" "/validate ${pp}" "$n" | tee "$(bash "$STORE" verdict-file "$n")"
      bash "$STORE" set-phase "$n" validate
      ;;
    open-pr)
      # Idempotent fallback: a green gate left no PR → re-run /validate (push+PR+notify).
      dir="$(_artifact_root "$branch")"
      pp="$(_plan_path_in "$dir" "$slug")"
      claude_run "$dir" "/validate ${pp}" "$n"
      ;;
    escalate)
      # Notify first (bias to delivery), then mark to prevent duplicates.
      local phase attempts
      phase="$(bash "$STORE" get-phase "$n")"
      attempts="$(bash "$STORE" get-attempts "$n")"
      "$NOTIFY" fail "Night Shift escalation" "#${n}: ${phase} gate red after ${attempts} attempts — needs human triage; last verdict: $(bash "$STORE" verdict-file "$n")" || true
      bash "$STORE" set-escalated "$n"
      ;;
    noop)
      : # terminal; main releases the claim
      ;;
    *)
      echo "dispatch: unknown decision '$decision'" >&2
      return 2
      ;;
  esac
}

# --- claim gate (a label, not an assignee) -----------------------------------
_claim()   { "$GH" issue edit "$1" --add-label    "$CLAIM_LABEL" >/dev/null 2>&1 || true; }
_release() { "$GH" issue edit "$1" --remove-label "$CLAIM_LABEL" >/dev/null 2>&1 || true; }

# --- decide: hand the snapshot to the pure decider (the ONLY policy) ----------
_field() { printf '%s\n' "$1" | grep -E "^$2=" | cut -d= -f2- || true; }
_decide() {  # snapshot-blob → decision on stdout; the decider's exit propagates
  local snap="$1"
  env -i \
    ISSUE_READY="$(_field "$snap" ISSUE_READY)" \
    PLAN_PRESENT="$(_field "$snap" PLAN_PRESENT)" \
    REPORT_PRESENT="$(_field "$snap" REPORT_PRESENT)" \
    GATE="$(_field "$snap" GATE)" \
    PR_OPEN="$(_field "$snap" PR_OPEN)" \
    ESCALATED="$(_field "$snap" ESCALATED)" \
    ATTEMPTS="$(_field "$snap" ATTEMPTS)" \
    MAX_ATTEMPTS="$MAX_ATTEMPTS_K" \
    bash "$DECIDER"
}

# --- run: selection → claim → bounded decide/dispatch loop --------------------
# The for-loop is a mechanical "keep asking the decider until noop" — it holds
# ZERO policy. Which action runs is 100% the decider's output.
run() {
  local n="$1" decision snap rc

  # Selection / claim gate (never double-grab; claim BEFORE any worktree).
  if _has_label "$n" "$CLAIM_LABEL"; then
    echo "skip: already claimed (#$n)"
    return 0
  fi
  if ! _has_label "$n" "$TRIGGER_LABEL"; then
    echo "skip: not ready (#$n)"
    return 0
  fi
  check_claude >/dev/null   # before the claim: a refusal here must not strand the Issue
  _claim "$n"

  local i
  for (( i = 1; i <= MAX_ITERS; i++ )); do
    # Unknown state → drop the claim: the artifacts are on disk, so the next poll resumes here.
    snap="$(gather_snapshot "$n")" || { rc=$?; _release "$n"; return "$rc"; }
    # Count the red gate (once) before the decider reads it, then re-gather
    # so the snapshot forwarded to the decider reflects the new ATTEMPTS.
    if [ "$(_field "$snap" GATE)" = "red" ]; then
      bash "$STORE" count-red "$n"
      snap="$(gather_snapshot "$n")" || { rc=$?; _release "$n"; return "$rc"; }
    fi
    rc=0; decision="$(_decide "$snap")" || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "decider exited $rc for #$n (out of scope this slice)" >&2
      return "$rc"
    fi
    case "$decision" in
      noop)
        _release "$n"          # terminal (PR open or escalated) → drop the claim
        echo "done: #$n (released $CLAIM_LABEL)"
        return 0
        ;;
      run-plan|run-implement|run-validate|open-pr|retry-reimplement|retry-replan|escalate)
        dispatch "$decision" "$n"
        ;;
      *)
        echo "unexpected decision '$decision' for #$n" >&2
        return 4
        ;;
    esac
  done

  echo "iteration cap hit (#$n, MAX_ITERS=$MAX_ITERS)" >&2
  return 3
}

usage() {
  echo "usage: $(basename "$0") <issue-number>|run <N>|snapshot <N>|resolve-slug <N>|dispatch <decision> <N>|report <N> <text>|check-claude" >&2
}

# --- subcommand entry --------------------------------------------------------
main() {
  local cmd="${1:-}"
  case "$cmd" in
    resolve-slug) resolve_slug "${2:?usage: resolve-slug <N>}" ;;
    snapshot)     gather_snapshot "${2:?usage: snapshot <N>}" ;;
    dispatch)     dispatch "${2:?usage: dispatch <decision> <N>}" "${3:?usage: dispatch <decision> <N>}" ;;
    run)          run "${2:?usage: run <N>}" ;;
    report)       report_blocked "${2:?usage: report <N> <text>}" "${3:?usage: report <N> <text>}" ;;
    check-claude) check_claude ;;
    ''|-h|--help) usage ;;
    *)
      if grep -qE '^[0-9]+$' <<< "$cmd"; then
        run "$cmd"        # primary entry point: night_shift_run.sh <issue-number>
      else
        usage
        exit 2
      fi
      ;;
  esac
}

main "$@"
