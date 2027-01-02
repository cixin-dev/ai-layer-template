#!/usr/bin/env bash
# Unit tests for the thin executor (scripts/night_shift_run.sh).
#
# Every external — claude, gh, git state — is dependency-injected so the
# deterministic seams (snapshot mapping, slug resolution, decision dispatch,
# claim gate, terminal release, MAX_ITERS) run offline with zero credit spend.
# Mirror: scripts/loop_state.test.sh (harness), scripts/notify.test.sh (logging
# fakes), scripts/night_shift_decide.test.sh (decider invocation).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RUN="$SCRIPT_DIR/night_shift_run.sh"

WORK="$(mktemp -d /tmp/nightshiftruntest.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0

assert_eq() {  # $1 got  $2 want  $3 desc
  if [ "$1" != "$2" ]; then
    echo "FAIL: $3 (want '$2' got '$1')"
    FAILURES=$((FAILURES + 1))
  fi
}

assert_contains() {  # $1 haystack  $2 needle  $3 desc
  if ! grep -qF -- "$2" <<< "$1"; then
    echo "FAIL: $3 (missing '$2')"
    FAILURES=$((FAILURES + 1))
  fi
}

assert_not_contains() {  # $1 haystack  $2 needle  $3 desc
  if grep -qF -- "$2" <<< "$1"; then
    echo "FAIL: $3 (unexpected '$2')"
    FAILURES=$((FAILURES + 1))
  fi
}

nlines() { wc -l < "$1" | tr -d ' '; }  # line count of a (possibly empty) file

# Extract KEY's value from a `KEY=value` snapshot blob.
field() { printf '%s\n' "$1" | grep -E "^$2=" | cut -d= -f2-; }

# A fresh git repo with one commit (so branches can be created).
mkrepo() {
  local d; d="$(mktemp -d "$WORK/repo.XXXXXX")"
  git -C "$d" init -q
  git -C "$d" config user.email t@t
  git -C "$d" config user.name t
  git -C "$d" commit -q --allow-empty -m init
  printf '%s\n' "$d"
}

# --- fake gh -----------------------------------------------------------------
# Static cases: FAKE_LABELS / FAKE_PR. Stateful drive: when SIM_STATE is set, the
# claim is a `claimed` marker (so `issue view` reflects it dynamically) and the PR
# is a `pr-open` marker (so `pr list` flips once /validate "opens" it). All calls
# are appended to GH_LOG and TIMELINE for ordering assertions.
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" << 'EOF'
#!/usr/bin/env bash
[ -n "${GH_LOG:-}" ]   && echo "gh $*"   >> "$GH_LOG"
[ -n "${TIMELINE:-}" ] && echo "gh $*"   >> "$TIMELINE"
[ "${FAKE_GH_FAIL:-}" = "$1 $2" ] && exit 1
case "$1 $2" in
  "issue view")
    [ -n "${FAKE_LABELS:-}" ] && printf '%s\n' "$FAKE_LABELS"
    if [ -n "${SIM_STATE:-}" ] && [ -f "$SIM_STATE/claimed" ]; then printf 'in-progress\n'; fi
    ;;
  "issue edit")
    if [ -n "${SIM_STATE:-}" ]; then
      case "$*" in
        *"--add-label in-progress"*)    : > "$SIM_STATE/claimed" ;;
        *"--remove-label in-progress"*) rm -f "$SIM_STATE/claimed" ;;
      esac
    fi
    ;;
  "pr list")
    if [ -n "${SIM_STATE:-}" ] && [ -f "$SIM_STATE/pr-open" ]; then
      printf '[{"number":1}]\n'
    else
      printf '%s\n' "${FAKE_PR:-[]}"
    fi
    ;;
esac
exit 0
EOF
chmod +x "$BIN/gh"
export NIGHT_SHIFT_GH="$BIN/gh"

# --- fake claude -------------------------------------------------------------
# Always logs its cwd + the slash command (CLAUDE_LOG and TIMELINE). With
# SIM_MODE=1 it also simulates each phase's durable-artifact effect, so the NEXT
# gather_snapshot advances the decider — proving the executor carries no loop logic.
cat > "$BIN/claude" << 'EOF'
#!/usr/bin/env bash
# `--version` answers the spawner floor check (FAKE_CLAUDE_VERSION, default 2.1.269).
if [ "${1:-}" = "--version" ]; then echo "${FAKE_CLAUDE_VERSION:-2.1.269} (Claude Code)"; exit 0; fi
# `auth status` answers the sign-in check (FAKE_AUTH_RC, default signed in).
if [ "${1:-}" = "auth" ]; then exit "${FAKE_AUTH_RC:-0}"; fi
# claude_run invokes `claude -p "<slash command>"`, so the command is $2.
cmd="$2"
[ -n "${CLAUDE_LOG:-}" ] && echo "claude cwd=$PWD args=$cmd" >> "$CLAUDE_LOG"
[ -n "${TIMELINE:-}" ]   && echo "claude cwd=$PWD args=$cmd" >> "$TIMELINE"
[ -n "${ARGS_LOG:-}" ]   && printf '%s\n' "$@" > "$ARGS_LOG"
[ -n "${FAKE_JSON:-}" ]  && printf '%s\n' "$FAKE_JSON"
[ -n "${FAKE_WRITE:-}" ] && printf 'revised plan\n' > "$FAKE_WRITE"
# FAKE_REPORT=<executor>: the session reports that it is blocked, on the phase FAKE_REPORT_AT (default any).
case "$cmd" in "${FAKE_REPORT_AT:-/}"*)
  [ -n "${FAKE_REPORT:-}" ] && "$FAKE_REPORT" report 61 "main has uncommitted changes" >/dev/null ;;
esac
if [ "${SIM_MODE:-0}" = "1" ]; then
  : "${SIM_N:?}" "${SIM_SLUG:?}" "${SIM_ROOT:?}" "${SIM_STATE:?}"
  case "$cmd" in
    *"/plan "*)
      # SIM_LOSE_REPLAN=1: a second /plan writes under another name.
      [ "${SIM_LOSE_REPLAN:-0}" = "1" ] && [ -f "$SIM_ROOT/.agents/plans/$SIM_SLUG.plan.md" ] && SIM_SLUG=renamed
      mkdir -p "$SIM_ROOT/.agents/plans"
      printf '| Issue | #%s |\n' "$SIM_N" >> "$SIM_ROOT/.agents/plans/$SIM_SLUG.plan.md" ;;
    *"/implement "*)
      mkdir -p "$SIM_ROOT/.agents/reports"
      : > "$SIM_ROOT/.agents/reports/$SIM_SLUG-report.md" ;;
    *"/validate "*)
      # SIM_FAIL_VALIDATE=1 leaves validate as a no-op (never greens) to simulate red gate.
      if [ "${SIM_FAIL_VALIDATE:-0}" != "1" ]; then
        mkdir -p "$SIM_ROOT/.agents/plans/completed"
        mv "$SIM_ROOT/.agents/plans/$SIM_SLUG.plan.md" \
           "$SIM_ROOT/.agents/plans/completed/$SIM_SLUG.plan.md" 2>/dev/null \
           || : > "$SIM_ROOT/.agents/plans/completed/$SIM_SLUG.plan.md"
        : > "$SIM_STATE/pr-open"
      fi ;;
  esac
fi
exit "${FAKE_RC:-0}"
EOF
chmod +x "$BIN/claude"
export NIGHT_SHIFT_CLAUDE="$BIN/claude"

# --- fake notify -------------------------------------------------------------
# Logs "notify level title message" to NOTIFY_LOG when set.
cat > "$BIN/notify" << 'EOF'
#!/usr/bin/env bash
[ -n "${NOTIFY_LOG:-}" ] && printf 'notify %s\n' "$*" >> "$NOTIFY_LOG"
exit 0
EOF
chmod +x "$BIN/notify"

# =============================================================================
# Slice A — resolve-slug
# =============================================================================

# (A1) draft path: a plan file carrying the Issue marker resolves to its slug.
R="$(mktemp -d "$WORK/draft.XXXXXX")"
mkdir -p "$R/.agents/plans"
printf '| Issue | #61 |\n' > "$R/.agents/plans/the-feature.plan.md"
got="$(NIGHT_SHIFT_ROOT="$R" bash "$RUN" resolve-slug 61)"
assert_eq "$got" "the-feature" "(A1) resolve-slug from draft marker"

# (A2) branch path is authoritative post-implement (no draft present).
R="$(mkrepo)"
git -C "$R" branch feat/61-shipped
got="$(NIGHT_SHIFT_ROOT="$R" bash "$RUN" resolve-slug 61)"
assert_eq "$got" "shipped" "(A2) resolve-slug from branch (authoritative)"

# (A3) nothing present → empty slug.
R="$(mktemp -d "$WORK/empty.XXXXXX")"
got="$(NIGHT_SHIFT_ROOT="$R" bash "$RUN" resolve-slug 61)"
assert_eq "$got" "" "(A3) resolve-slug none → empty"

# =============================================================================
# Slice A — snapshot (artifact → decider env mapping)
# =============================================================================

# (A4) pre-plan: ready Issue, no artifacts.
R="$(mktemp -d "$WORK/preplan.XXXXXX")"
snap="$(NIGHT_SHIFT_ROOT="$R" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" ISSUE_READY)"    "1"     "(A4) ready label → ISSUE_READY=1"
assert_eq "$(field "$snap" PLAN_PRESENT)"   "0"     "(A4) no plan → PLAN_PRESENT=0"
assert_eq "$(field "$snap" REPORT_PRESENT)" "0"     "(A4) no report → REPORT_PRESENT=0"
assert_eq "$(field "$snap" GATE)"           "unrun" "(A4) no completed → GATE=unrun"
assert_eq "$(field "$snap" PR_OPEN)"        "0"     "(A4) no PR → PR_OPEN=0"
assert_eq "$(field "$snap" ESCALATED)"      "0"     "(A4) no escalation marker → ESCALATED=0"

# (A5) post-plan draft: plan present, no report.
R="$(mktemp -d "$WORK/postplan.XXXXXX")"
mkdir -p "$R/.agents/plans"
printf '| Issue | #61 |\n' > "$R/.agents/plans/the-feature.plan.md"
snap="$(NIGHT_SHIFT_ROOT="$R" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" PLAN_PRESENT)"   "1"     "(A5) draft plan → PLAN_PRESENT=1"
assert_eq "$(field "$snap" REPORT_PRESENT)" "0"     "(A5) no report yet → REPORT_PRESENT=0"
assert_eq "$(field "$snap" GATE)"           "unrun" "(A5) draft not completed → GATE=unrun"

# (A6) FAITHFULNESS: report present + plan NOT in completed/ ⇒ GATE=unrun.
# piv_check.sh goes green once plan+report exist (before /validate archives), so the
# executor must NOT derive GATE from that — only completed/ presence means validate passed.
R="$(mkrepo)"
git -C "$R" branch feat/61-the-feature
mkdir -p "$R/.agents/plans" "$R/.agents/reports"
printf '| Issue | #61 |\n' > "$R/.agents/plans/the-feature.plan.md"
: > "$R/.agents/reports/the-feature-report.md"
snap="$(NIGHT_SHIFT_ROOT="$R" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" REPORT_PRESENT)" "1"     "(A6) report present → REPORT_PRESENT=1"
assert_eq "$(field "$snap" GATE)"           "unrun" "(A6) report present but not archived → GATE=unrun"

# (A7) FAITHFULNESS: plan archived to completed/ ⇒ GATE=green.
R="$(mkrepo)"
git -C "$R" branch feat/61-the-feature
mkdir -p "$R/.agents/plans/completed" "$R/.agents/reports"
: > "$R/.agents/plans/completed/the-feature.plan.md"
: > "$R/.agents/reports/the-feature-report.md"
snap="$(NIGHT_SHIFT_ROOT="$R" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" PLAN_PRESENT)"   "1"      "(A7) completed plan still counts as present"
assert_eq "$(field "$snap" GATE)"           "green"  "(A7) completed/ present → GATE=green"

# (A8) PR open → PR_OPEN=1.
R="$(mkrepo)"
git -C "$R" branch feat/61-the-feature
snap="$(NIGHT_SHIFT_ROOT="$R" FAKE_LABELS="ready-for-agent" FAKE_PR='[{"number":7}]' bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" PR_OPEN)"        "1"      "(A8) non-empty pr list → PR_OPEN=1"

# (A9) worktree root switch: artifacts in the worktree (not ROOT) are still seen.
R="$(mkrepo)"
git -C "$R" branch feat/61-the-feature
WT="$WORK/wt-the-feature"
git -C "$R" worktree add -q "$WT" feat/61-the-feature
mkdir -p "$WT/.agents/reports"
: > "$WT/.agents/reports/the-feature-report.md"
snap="$(NIGHT_SHIFT_ROOT="$R" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" REPORT_PRESENT)" "1"      "(A9) report read from worktree, not ROOT"

# (A-red) phase=validate + report present + no completed/ + no escalation → GATE=red.
R="$(mkrepo)"; git -C "$R" branch feat/61-red-feature
WT_RED="$WORK/wt-red"; git -C "$R" worktree add -q "$WT_RED" feat/61-red-feature
mkdir -p "$WT_RED/.agents/plans" "$WT_RED/.agents/reports"
printf '| Issue | #61 |\n' > "$WT_RED/.agents/plans/red-feature.plan.md"
: > "$WT_RED/.agents/reports/red-feature-report.md"
ST_RED="$WORK/state-red"
NIGHT_SHIFT_STATE_DIR="$ST_RED" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
snap="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST_RED" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" GATE)"      "red" "(A-red) phase=validate + report + no completed → GATE=red"
assert_eq "$(field "$snap" ESCALATED)" "0"   "(A-red) no escalation marker → ESCALATED=0"

# (A-green-prec) completed/ present + phase=validate → GATE=green (green takes precedence).
R2="$(mkrepo)"; git -C "$R2" branch feat/61-red-feature
WT_GP="$WORK/wt-gp"; git -C "$R2" worktree add -q "$WT_GP" feat/61-red-feature
mkdir -p "$WT_GP/.agents/plans/completed" "$WT_GP/.agents/reports"
: > "$WT_GP/.agents/plans/completed/red-feature.plan.md"
: > "$WT_GP/.agents/reports/red-feature-report.md"
ST_GP="$WORK/state-gp"
NIGHT_SHIFT_STATE_DIR="$ST_GP" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
snap="$(NIGHT_SHIFT_ROOT="$R2" NIGHT_SHIFT_STATE_DIR="$ST_GP" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" GATE)" "green" "(A-green-prec) completed/ present overrides phase=validate → GATE=green"

# (A-esc) escalated + phase=validate + report → GATE not red (unrun); ESCALATED=1.
R3="$(mkrepo)"; git -C "$R3" branch feat/61-red-feature
WT_ESC="$WORK/wt-esc"; git -C "$R3" worktree add -q "$WT_ESC" feat/61-red-feature
mkdir -p "$WT_ESC/.agents/plans" "$WT_ESC/.agents/reports"
printf '| Issue | #61 |\n' > "$WT_ESC/.agents/plans/red-feature.plan.md"
: > "$WT_ESC/.agents/reports/red-feature-report.md"
ST_ESC="$WORK/state-esc"
NIGHT_SHIFT_STATE_DIR="$ST_ESC" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
NIGHT_SHIFT_STATE_DIR="$ST_ESC" bash "$SCRIPT_DIR/loop_state.sh" set-escalated 61
snap="$(NIGHT_SHIFT_ROOT="$R3" NIGHT_SHIFT_STATE_DIR="$ST_ESC" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" GATE)"      "unrun" "(A-esc) escalated suppresses red → GATE=unrun"
assert_eq "$(field "$snap" ESCALATED)" "1"     "(A-esc) set-escalated → ESCALATED=1 in snapshot"

# (A-attempts) incr-attempts × 2 → snapshot emits ATTEMPTS=2.
R4="$(mkrepo)"; git -C "$R4" branch feat/61-the-feature
ST_ATT="$WORK/state-att"
NIGHT_SHIFT_STATE_DIR="$ST_ATT" bash "$SCRIPT_DIR/loop_state.sh" incr-attempts 61 >/dev/null
NIGHT_SHIFT_STATE_DIR="$ST_ATT" bash "$SCRIPT_DIR/loop_state.sh" incr-attempts 61 >/dev/null
snap="$(NIGHT_SHIFT_ROOT="$R4" NIGHT_SHIFT_STATE_DIR="$ST_ATT" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" ATTEMPTS)" "2" "(A-attempts) two incr-attempts → ATTEMPTS=2 in snapshot"

# (A-noesc) fresh task → ESCALATED=0 and ATTEMPTS=0 in snapshot.
R5="$(mkrepo)"; git -C "$R5" branch feat/61-the-feature
ST_NOESC="$WORK/state-noesc"
snap="$(NIGHT_SHIFT_ROOT="$R5" NIGHT_SHIFT_STATE_DIR="$ST_NOESC" FAKE_LABELS="ready-for-agent" bash "$RUN" snapshot 61)"
assert_eq "$(field "$snap" ESCALATED)" "0" "(A-noesc) fresh task → ESCALATED=0"
assert_eq "$(field "$snap" ATTEMPTS)"  "0" "(A-noesc) fresh task → ATTEMPTS=0"

# =============================================================================
# Slice B — dispatch (one decision → the correct command in the correct cwd)
# =============================================================================

# (B1) run-plan → /plan in the clone root; phase recorded.
R="$(mktemp -d "$WORK/disp-plan.XXXXXX")"
ST="$WORK/state-b1"; CLOG="$WORK/clog-b1"; : > "$CLOG"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" CLAUDE_LOG="$CLOG" \
  bash "$RUN" dispatch run-plan 61
log="$(cat "$CLOG")"
assert_contains "$log" "args=/plan 61" "(B1) run-plan invokes /plan 61"
assert_contains "$log" "cwd=$R"        "(B1) run-plan runs in the clone root"
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61)" \
          "plan" "(B1) run-plan records phase=plan"

# (B2) run-implement → /implement with the ROOT draft path; phase recorded.
R="$(mktemp -d "$WORK/disp-impl.XXXXXX")"
mkdir -p "$R/.agents/plans"
printf '| Issue | #61 |\n' > "$R/.agents/plans/foo.plan.md"
ST="$WORK/state-b2"; CLOG="$WORK/clog-b2"; : > "$CLOG"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" CLAUDE_LOG="$CLOG" \
  bash "$RUN" dispatch run-implement 61
log="$(cat "$CLOG")"
assert_contains "$log" "args=/implement $R/.agents/plans/foo.plan.md" "(B2) run-implement passes the ROOT draft path"
assert_contains "$log" "cwd=$R" "(B2) run-implement runs in the clone root"
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61)" \
          "implement" "(B2) run-implement records phase=implement"

# (B3) run-validate → /validate in the WORKTREE with the worktree plan path.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
WT="$WORK/wt-b3"; git -C "$R" worktree add -q "$WT" feat/61-foo
mkdir -p "$WT/.agents/plans"; : > "$WT/.agents/plans/foo.plan.md"
ST="$WORK/state-b3"; CLOG="$WORK/clog-b3"; GLOG="$WORK/glog-b3"; : > "$CLOG"; : > "$GLOG"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" CLAUDE_LOG="$CLOG" GH_LOG="$GLOG" \
  bash "$RUN" dispatch run-validate 61
log="$(cat "$CLOG")"
assert_contains "$log" "args=/validate $WT/.agents/plans/foo.plan.md" "(B3) run-validate passes the worktree plan path"
assert_contains "$log" "cwd=$WT" "(B3) run-validate runs in the feature worktree"
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61)" \
          "validate" "(B3) run-validate records phase=validate"
# (B5) the executor delegates push/PR/notify to /validate — it calls no gh itself.
assert_eq "$(nlines "$GLOG")" "0" "(B5) dispatch performs no gh of its own (no push/PR/notify)"
assert_not_contains "$log" "push"      "(B5) dispatch issues no git push"
assert_not_contains "$log" "pr create" "(B5) dispatch opens no PR"

# (B4) open-pr (idempotent fallback) → re-invoke /validate on the archived plan.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
WT="$WORK/wt-b4"; git -C "$R" worktree add -q "$WT" feat/61-foo
mkdir -p "$WT/.agents/plans/completed"; : > "$WT/.agents/plans/completed/foo.plan.md"
CLOG="$WORK/clog-b4"; : > "$CLOG"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b4" CLAUDE_LOG="$CLOG" \
  bash "$RUN" dispatch open-pr 61
log="$(cat "$CLOG")"
assert_contains "$log" "args=/validate $WT/.agents/plans/completed/foo.plan.md" "(B4) open-pr re-invokes /validate on the archived plan"
assert_contains "$log" "cwd=$WT" "(B4) open-pr runs in the feature worktree"

# (B-reimpl) retry-reimplement → /implement <wt>/<plan> in cwd=worktree; phase=implement.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
WT_RI="$WORK/wt-b-reimpl"; git -C "$R" worktree add -q "$WT_RI" feat/61-foo
mkdir -p "$WT_RI/.agents/plans"; : > "$WT_RI/.agents/plans/foo.plan.md"
ST_RI="$WORK/state-b-reimpl"; CLOG_RI="$WORK/clog-b-reimpl"; : > "$CLOG_RI"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST_RI" CLAUDE_LOG="$CLOG_RI" \
  bash "$RUN" dispatch retry-reimplement 61
log_ri="$(cat "$CLOG_RI")"
assert_contains "$log_ri" "args=/implement $WT_RI/.agents/plans/foo.plan.md" "(B-reimpl) retry-reimplement passes the worktree plan path"
assert_contains "$log_ri" "cwd=$WT_RI"                                        "(B-reimpl) retry-reimplement runs in the worktree"
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST_RI" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61)" \
          "implement" "(B-reimpl) retry-reimplement records phase=implement"

# A retry fixture: a worktree on feat/61-foo with a committed plan and one red gate. Sets R WT ST PLAN.
mkretry() {  # name
  R="$(mkrepo)"; WT="$WORK/wt-$1"; ST="$WORK/state-$1"; PLAN="$WT/.agents/plans/foo.plan.md"
  git -C "$R" worktree add -q -b feat/61-foo "$WT"
  mkdir -p "$WT/.agents/plans"; echo "old plan" > "$PLAN"
  git -C "$WT" add -A; git -C "$WT" commit -qm "docs(plan): add foo plan"
  NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
  NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" incr-attempts 61 >/dev/null
  echo "E2E: FAIL — check-xyz exits 1" > "$ST/61.verdict"
}
phase_of() { NIGHT_SHIFT_STATE_DIR="$1" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61; }

# (B-replan) retry-replan → /plan 61 in the worktree, told the path /implement will read. The new
# plan is committed on the branch, alone; phase=plan.
mkretry b-replan; CLOG_RP="$WORK/clog-b-replan"; AL="$WORK/args-b-replan"; : > "$CLOG_RP"
echo "half-done work" > "$WT/other.txt"; git -C "$WT" add other.txt
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" CLAUDE_LOG="$CLOG_RP" ARGS_LOG="$AL" FAKE_WRITE="$PLAN" \
  bash "$RUN" dispatch retry-replan 61
assert_contains "$(cat "$CLOG_RP")" "cwd=$WT args=/plan 61" "(B-replan) retry-replan invokes /plan 61 in the worktree"
assert_contains "$(cat "$AL")" "$PLAN" "(B-replan) the session is given the path /implement will read"
assert_contains "$(cat "$AL")" "check-xyz exits 1" "(B-replan) the session is given the failing check"
assert_eq "$(git -C "$WT" show HEAD:.agents/plans/foo.plan.md)" "revised plan" "(B-replan) the new plan is committed"
assert_eq "$(git -C "$WT" show --format= --name-only HEAD)" ".agents/plans/foo.plan.md" "(B-replan) nothing else is committed with it"
assert_eq "$(phase_of "$ST")" "plan" "(B-replan) retry-replan records phase=plan"

# (B-replan-lost) the session wrote its plan elsewhere: not recorded, so the gate still reads red.
mkretry b-lost
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_WRITE="$WT/.agents/plans/renamed.plan.md" \
  bash "$RUN" dispatch retry-replan 61 2>&1)"
assert_eq "$(phase_of "$ST")" "validate" "(B-replan-lost) a renamed plan is not recorded as a re-plan"
assert_contains "$OUT" "$PLAN" "(B-replan-lost) names the plan that did not change"
assert_eq "$(git -C "$WT" rev-list --count HEAD)" "2" "(B-replan-lost) nothing committed"

# (B-replan-self) the session committed the plan itself: no second commit, still recorded.
mkretry b-self
cat > "$WORK/committing-claude" << EOF
#!/usr/bin/env bash
[ "\$1" = "--version" ] && exec "$BIN/claude" --version
echo "revised plan" > "$PLAN"; git -C "$WT" commit -qam "own commit"
EOF
chmod +x "$WORK/committing-claude"
NIGHT_SHIFT_CLAUDE="$WORK/committing-claude" NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" \
  bash "$RUN" dispatch retry-replan 61
assert_eq "$(git -C "$WT" log -1 --format=%s)" "own commit" "(B-replan-self) no second commit"
assert_eq "$(phase_of "$ST")" "plan" "(B-replan-self) recorded as a re-plan"

# (B-verdict) /validate's text is kept for the retry, and only a retry is given it.
mkretry b-verdict; AL="$WORK/args-b-verdict"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_JSON='{"result":"E2E: FAIL — check-abc exits 7"}' \
  bash "$RUN" dispatch run-validate 61 >/dev/null
for d in retry-reimplement run-implement; do   # run-implement is what follows a re-plan
  NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" ARGS_LOG="$AL" bash "$RUN" dispatch "$d" 61
  assert_contains "$(cat "$AL")" "check-abc exits 7" "(B-verdict) $d is given the failing check"
done
assert_not_contains "$(cat "$AL")" "check-xyz" "(B-verdict) only the latest verdict is handed over"
for d in run-plan run-implement; do
  NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b-first" ARGS_LOG="$AL" bash "$RUN" dispatch "$d" 61
  assert_not_contains "$(cat "$AL")" "Night Shift retry" "(B-verdict) first-attempt $d carries no retry note"
done

# (B-verdict-big) a verdict longer than one argv string may be (128 KiB) still starts the session.
mkretry b-big; AL="$WORK/args-b-big"
{ head -c 200000 /dev/zero | tr '\0' x; echo; echo "check-last exits 9"; } > "$ST/61.verdict"
RC=0; NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" ARGS_LOG="$AL" \
  bash "$RUN" dispatch retry-reimplement 61 || RC=$?
assert_eq "$RC" "0" "(B-verdict-big) the session starts"
assert_contains "$(tail -c 500 "$AL" 2>/dev/null)" "check-last exits 9" "(B-verdict-big) keeps the end of the text"

# (B-validate-rc) a crashed /validate is not recorded: its rc survives the pipe that keeps the text.
mkretry b-rc; NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
RC=0; NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_RC=7 \
  bash "$RUN" dispatch run-validate 61 >/dev/null || RC=$?
assert_eq "$RC" "7" "(B-validate-rc) the session's rc propagates"
assert_eq "$(phase_of "$ST")" "implement" "(B-validate-rc) phase not recorded"

# (B-escalate) escalate → notify(fail, phase+attempts), set-escalated; no claude, no pr.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
WT_ESC2="$WORK/wt-b-esc"; git -C "$R" worktree add -q "$WT_ESC2" feat/61-foo
ST_ESC2="$WORK/state-b-esc"
NIGHT_SHIFT_STATE_DIR="$ST_ESC2" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
NIGHT_SHIFT_STATE_DIR="$ST_ESC2" bash "$SCRIPT_DIR/loop_state.sh" incr-attempts 61 >/dev/null
NIGHT_SHIFT_STATE_DIR="$ST_ESC2" bash "$SCRIPT_DIR/loop_state.sh" incr-attempts 61 >/dev/null
NIGHT_SHIFT_STATE_DIR="$ST_ESC2" bash "$SCRIPT_DIR/loop_state.sh" incr-attempts 61 >/dev/null
CLOG_ESC2="$WORK/clog-b-esc"; GLOG_ESC2="$WORK/glog-b-esc"; NLOG_ESC2="$WORK/nlog-b-esc"
: > "$CLOG_ESC2"; : > "$GLOG_ESC2"; : > "$NLOG_ESC2"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST_ESC2" \
  CLAUDE_LOG="$CLOG_ESC2" GH_LOG="$GLOG_ESC2" \
  NOTIFY_LOG="$NLOG_ESC2" NIGHT_SHIFT_NOTIFY="$BIN/notify" \
  bash "$RUN" dispatch escalate 61
nlog_esc2="$(cat "$NLOG_ESC2")"
assert_contains "$nlog_esc2"  "fail"     "(B-escalate) notify called with level=fail"
assert_contains "$nlog_esc2"  "validate" "(B-escalate) notify message contains phase"
assert_contains "$nlog_esc2"  "3"        "(B-escalate) notify message contains attempt count"
assert_contains "$nlog_esc2"  "$ST_ESC2/61.verdict" "(B-escalate) notify message says where the last verdict is"
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST_ESC2" bash "$SCRIPT_DIR/loop_state.sh" get-escalated 61)" \
          "1" "(B-escalate) set-escalated marker written"
assert_eq "$(cat "$CLOG_ESC2")" "" "(B-escalate) no claude invocation on escalate"
assert_not_contains "$(cat "$GLOG_ESC2")" "pr create" "(B-escalate) no gh pr create on escalate"

# (B6) each session leaves one usage line, and its text still reaches the log.
R="$(mktemp -d "$WORK/b6.XXXXXX")"; ST="$WORK/state-b6"
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" \
  FAKE_JSON='{"result":"plan written","is_error":false,"num_turns":4,"total_cost_usd":1.25,"modelUsage":{"m":{"outputTokens":9}}}' \
  bash "$RUN" dispatch run-plan 61)"
assert_eq "$OUT" "plan written" "(B6) prints the result text, not the JSON"
assert_eq "$(jq -r '[.issue,.phase,.cost_usd,.models.m.outputTokens] | join(" ")' "$ST/usage.jsonl")" \
          "61 /plan 1.25 9" "(B6) usage line carries issue, phase, cost and tokens"

# (B7) phase sessions are denied `gh pr merge`.
AL="$WORK/args-b7"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b7" ARGS_LOG="$AL" bash "$RUN" dispatch run-plan 61
assert_contains "$(cat "$AL")" "Bash(gh pr merge *)" "(B7) merge denied on the command line"

# (B9) implement and validate are pinned to sonnet; /plan keeps the model in its frontmatter.
assert_not_contains "$(cat "$AL")" "--model" "(B9) run-plan passes no --model"
R="$(mktemp -d "$WORK/disp-model.XXXXXX")"
mkdir -p "$R/.agents/plans"
printf '| Issue | #61 |\n' > "$R/.agents/plans/foo.plan.md"
for decision in run-implement retry-reimplement run-validate open-pr; do
  AL="$WORK/args-b9-$decision"
  NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-b9-$decision" ARGS_LOG="$AL" \
    bash "$RUN" dispatch "$decision" 61 >/dev/null
  assert_contains "$(tr '\n' ' ' < "$AL")" "--model sonnet " "(B9) $decision runs on sonnet"
done

# (B8) is_error with rc 0 is a failed session: non-zero, and the phase is not recorded.
ST="$WORK/state-b8"; RC=0
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_JSON='{"result":"limit reached","is_error":true}' \
  bash "$RUN" dispatch run-plan 61 >/dev/null 2>&1 || RC=$?
assert_eq "$RC" "1" "(B8) is_error → exit 1"
assert_eq "$(phase_of "$ST")" "" "(B8) phase not recorded"
RC=0   # known-good: the same result without the error is a finished phase
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_JSON='{"result":"plan written","is_error":false}' \
  bash "$RUN" dispatch run-plan 61 >/dev/null 2>&1 || RC=$?
assert_eq "$RC $(phase_of "$ST")" "0 plan" "(B8) is_error false → recorded"

# (B9) a session is told how to report that it is blocked, and is allowed to run exactly that.
assert_contains "$(cat "$AL")" "Bash($RUN report *)" "(B9) the report command is allowed"
assert_contains "$(cat "$AL")" "$RUN report 61 " "(B9) the session is told the command, with its Issue number"
RC=0; NIGHT_SHIFT_STATE_DIR="$WORK/state-b9" bash "$RUN" report ../61 x >/dev/null 2>&1 || RC=$?
assert_eq "$RC" "2" "(B9) report refuses anything but an Issue number"

# (B10) blocked: the reason goes to the Issue and the phase is not recorded, so a blocked /validate
# is not a red gate. A report left over from an earlier session does not count.
mkretry b-blocked; GLOG="$WORK/glog-b10"; : > "$GLOG"
NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
RC=0; OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" GH_LOG="$GLOG" FAKE_REPORT="$RUN" \
  bash "$RUN" dispatch run-validate 61 2>&1)" || RC=$?
assert_eq "$RC $(phase_of "$ST")" "7 implement" "(B10) blocked /validate → exit 7, phase not recorded"
assert_contains "$(cat "$GLOG")" "issue comment 61 --body Night Shift stopped at /validate: main has uncommitted changes" "(B10) reason posted on the Issue"
assert_eq "$(ls "$ST" | grep -c blocked)" "0" "(B10) the report is used up"
echo "left over" > "$ST/61.blocked"; RC=0
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" bash "$RUN" dispatch run-validate 61 >/dev/null 2>&1 || RC=$?
assert_eq "$RC $(phase_of "$ST")" "0 validate" "(B10) a left-over report does not block the next session"
RC=0; OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_GH_FAIL="issue comment" FAKE_REPORT="$RUN" \
  bash "$RUN" dispatch run-validate 61 2>&1)" || RC=$?
assert_eq "$RC" "7" "(B10) a failed comment does not change the exit"
assert_contains "$OUT" "could not be posted" "(B10) a failed comment is said out loud"

# =============================================================================
# Slice C — drive loop + claim gate + selection
# =============================================================================

# (C1) skip an already-claimed Issue (never double-grab) — no claim, no dispatch.
R="$(mktemp -d "$WORK/c1.XXXXXX")"
ST="$WORK/sim-c1"; mkdir -p "$ST"; : > "$ST/claimed"   # already in-progress
TL="$WORK/tl-c1"; : > "$TL"
RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c1" \
        FAKE_LABELS="ready-for-agent" SIM_STATE="$ST" TIMELINE="$TL" \
        bash "$RUN" run 61 2>&1)" || RC=$?
assert_eq "$RC" "0" "(C1) already-claimed → exit 0"
assert_contains "$OUT" "skip: already claimed" "(C1) prints already-claimed skip"
assert_not_contains "$(cat "$TL")" "claude"     "(C1) no phase dispatched"
assert_not_contains "$(cat "$TL")" "issue edit" "(C1) no re-claim attempted"

# (C2) skip an Issue without the trigger label.
R="$(mktemp -d "$WORK/c2.XXXXXX")"
TL="$WORK/tl-c2"; : > "$TL"
RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c2" \
        FAKE_LABELS="" TIMELINE="$TL" \
        bash "$RUN" run 61 2>&1)" || RC=$?
assert_eq "$RC" "0" "(C2) not-ready → exit 0"
assert_contains "$OUT" "skip: not ready" "(C2) prints not-ready skip"
assert_not_contains "$(cat "$TL")" "claude" "(C2) no phase dispatched"

# (C3) full happy-path drive: every action comes from the decider, end to end.
# ROOT is a git repo with feat/61-foo pre-created (the state /implement would
# leave) so resolve_slug is stable without spinning a real worktree — the live
# Task 6 probe covers real worktrees end to end. SIM_MODE makes each fake phase
# write its durable artifact, advancing the snapshot for the next iteration.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
ST="$WORK/sim-c3"; mkdir -p "$ST"
TL="$WORK/tl-c3"; : > "$TL"
STATE_C3="$WORK/state-c3"
RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$STATE_C3" \
        FAKE_LABELS="ready-for-agent" SIM_STATE="$ST" TIMELINE="$TL" \
        SIM_MODE=1 SIM_N=61 SIM_SLUG=foo SIM_ROOT="$R" \
        bash "$RUN" run 61 2>&1)" || RC=$?
tl="$(cat "$TL")"
assert_eq "$RC" "0" "(C3) happy-path drive → exit 0"
assert_contains "$OUT" "done: #61" "(C3) reaches terminal done"
# exactly three phase sessions, in PIV order
assert_eq "$(printf '%s\n' "$tl" | grep -c 'claude .*args=/')" "3" "(C3) exactly 3 fresh phase sessions"
plan_ln="$(printf '%s\n' "$tl" | grep -n 'args=/plan '      | head -1 | cut -d: -f1)"
impl_ln="$(printf '%s\n' "$tl" | grep -n 'args=/implement ' | head -1 | cut -d: -f1)"
val_ln="$(printf '%s\n' "$tl" | grep -n 'args=/validate '   | head -1 | cut -d: -f1)"
[ "$plan_ln" -lt "$impl_ln" ] && [ "$impl_ln" -lt "$val_ln" ] \
  && ord_ok=yes || ord_ok=no
assert_eq "$ord_ok" "yes" "(C3) phases ran in plan→implement→validate order"
# claim BEFORE any worktree-creating dispatch (claim-before-worktree)
claim_ln="$(printf '%s\n' "$tl" | grep -n 'issue edit 61 --add-label in-progress' | head -1 | cut -d: -f1)"
first_dispatch_ln="$(printf '%s\n' "$tl" | grep -n 'claude .*args=/' | head -1 | cut -d: -f1)"
[ "$claim_ln" -lt "$first_dispatch_ln" ] && claim_ok=yes || claim_ok=no
assert_eq "$claim_ok" "yes" "(C3) in-progress claimed before any dispatch"
# release on terminal; executor never opens a PR itself
assert_contains "$tl" "issue edit 61 --remove-label in-progress" "(C3) claim released on terminal"
assert_not_contains "$tl" "pr create" "(C3) executor never opens the PR (delegated to /validate)"
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$STATE_C3" bash "$SCRIPT_DIR/loop_state.sh" get-phase 61)" \
          "validate" "(C3) last recorded phase is validate"

# (C4) terminal no-op: a PR already open → decider says noop → release, no dispatch.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
ST="$WORK/sim-c4"; mkdir -p "$ST"; : > "$ST/pr-open"   # PR already exists
TL="$WORK/tl-c4"; : > "$TL"
RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c4" \
        FAKE_LABELS="ready-for-agent" SIM_STATE="$ST" TIMELINE="$TL" \
        bash "$RUN" run 61 2>&1)" || RC=$?
assert_eq "$RC" "0" "(C4) terminal no-op → exit 0"
assert_contains "$OUT" "done: #61" "(C4) reaches done"
assert_not_contains "$(cat "$TL")" "claude" "(C4) no phase dispatched when PR already open"
assert_contains "$(cat "$TL")" "issue edit 61 --remove-label in-progress" "(C4) claim released"

# (C5) MAX_ITERS safety stop: a non-advancing phase never reaches noop → exit 3.
R="$(mktemp -d "$WORK/c5.XXXXXX")"   # plain dir, no artifacts ever appear
TL="$WORK/tl-c5"; : > "$TL"
RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c5" \
        FAKE_LABELS="ready-for-agent" TIMELINE="$TL" NIGHT_SHIFT_MAX_ITERS=3 \
        bash "$RUN" run 61 2>&1)" || RC=$?
assert_eq "$RC" "3" "(C5) runaway hits MAX_ITERS → exit 3"
assert_eq "$(printf '%s\n' "$(cat "$TL")" | grep -c 'claude .*args=/plan')" "3" "(C5) stopped after exactly MAX_ITERS iterations"

# (C6) a failed gh read is "unknown": before the claim nothing is claimed …
R="$(mktemp -d "$WORK/c6.XXXXXX")"; TL="$WORK/tl-c6"; : > "$TL"; RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c6" FAKE_LABELS="ready-for-agent" \
        TIMELINE="$TL" FAKE_GH_FAIL="issue view" bash "$RUN" run 61 2>&1)" || RC=$?
assert_eq "$RC" "6" "(C6) unreadable labels → exit 6"
assert_not_contains "$(cat "$TL")" "issue edit" "(C6) nothing claimed"
# … and after it the claim is dropped and no session is spent (it used to read as "no PR").
R="$(mkrepo)"; git -C "$R" branch feat/61-foo; TL="$WORK/tl-c6b"; : > "$TL"; RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c6b" FAKE_LABELS="ready-for-agent" \
        TIMELINE="$TL" FAKE_GH_FAIL="pr list" bash "$RUN" run 61 2>&1)" || RC=$?
assert_eq "$RC" "6" "(C6) unreadable PR state → exit 6"
assert_contains "$(cat "$TL")" "--remove-label in-progress" "(C6) claim released"
assert_not_contains "$(cat "$TL")" "args=/" "(C6) no phase spawned on unknown state"

# (C7) a blocked session stops the task after ONE session, not at the cap, and keeps the claim.
R="$(mktemp -d "$WORK/c7.XXXXXX")"; TL="$WORK/tl-c7"; : > "$TL"; RC=0
OUT="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c7" FAKE_LABELS="ready-for-agent" \
        TIMELINE="$TL" FAKE_REPORT="$RUN" bash "$RUN" run 61 2>&1)" || RC=$?
assert_eq "$RC" "7" "(C7) blocked → exit 7"
assert_eq "$(grep -c 'args=/' "$TL")" "1" "(C7) one session, not MAX_ITERS"
assert_contains "$OUT" "blocked: #61 at /plan — main has uncommitted changes" "(C7) reason in the log"
assert_not_contains "$(cat "$TL")" "--remove-label" "(C7) claim kept: a human has to look"

# (C8) one red gate is one attempt, however often the retry after it is interrupted.
mkretry c8; mkdir -p "$WT/.agents/reports"; : > "$WT/.agents/reports/foo-report.md"
NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" clear 61
NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 validate
TL="$WORK/tl-c8"; NL="$WORK/nlog-c8"; : > "$TL"; : > "$NL"; rcs=""
for _ in 1 2 3; do
  RC=0; NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_LABELS="ready-for-agent" TIMELINE="$TL" \
    NOTIFY_LOG="$NL" NIGHT_SHIFT_NOTIFY="$BIN/notify" FAKE_RC=1 bash "$RUN" run 61 >/dev/null 2>&1 || RC=$?
  rcs="$rcs$RC "
done
assert_eq "$rcs" "1 1 1 " "(C8) every interrupted retry fails"
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" get-attempts 61)" "1" "(C8) one red gate, one attempt"
assert_eq "$(sed -n 's/.*args=\/\([a-z]*\) .*/\1/p' "$TL" | tr '\n' ' ')" "implement implement implement " "(C8) the same retry each time"
assert_eq "$(cat "$NL")" "" "(C8) not escalated"

# limit_run JSON [VAR=val…] — one drive of the fixture into a session that fails with JSON. Sets RC.
limit_run() {
  local json="$1"; shift; RC=0
  env NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" FAKE_LABELS="ready-for-agent" SIM_STATE="$SIM" \
    NOTIFY_LOG="$NL" NIGHT_SHIFT_NOTIFY="$BIN/notify" FAKE_RC=1 FAKE_JSON="$json" "$@" \
    bash "$RUN" run 61 >/dev/null 2>&1 || RC=$?
}
is_there() { [ -e "$1" ] && echo yes || echo no; }

# (C9) usage limit → rc 8, claim released, same phase, a time to wait for, and one push per limit.
# The JSON is what claude 2.1.358 printed against a fake API that answered with a real limit's headers.
mkretry c9; mkdir -p "$WT/.agents/reports"; : > "$WT/.agents/reports/foo-report.md"
NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
SIM="$WORK/sim-c9"; mkdir -p "$SIM"; NL="$WORK/nlog-c9"; : > "$NL"
LIMIT='{"is_error":true,"api_error_status":429,"api_error":"usage_limit_reached","total_cost_usd":0,"result":"You'"'"'ve hit your session limit · resets 12am (Asia/Taipei)"}'
limit_run "$LIMIT" NIGHT_SHIFT_LIMIT_WAIT=600
assert_eq "$RC $(phase_of "$ST")" "8 implement" "(C9) usage limit → exit 8, phase not recorded"
assert_eq "$(is_there "$SIM/claimed")" "no" "(C9) claim released"
left=$(( $(cat "$ST/usage-limit" 2>/dev/null || echo 0) - $(date +%s) ))
[ "$left" -gt 500 ] && [ "$left" -le 600 ] && wait_ok=yes || wait_ok="no ($left)"
assert_eq "$wait_ok" "yes" "(C9) next try is NIGHT_SHIFT_LIMIT_WAIT away"
assert_contains "$(cat "$NL")" "resets 12am" "(C9) the push says which limit"
limit_run "$LIMIT"
assert_eq "$RC $(nlines "$NL")" "8 1" "(C9) the same limit again → no second push"
limit_run "${LIMIT/\"total_cost_usd\":0/\"total_cost_usd\":1.5}"
assert_eq "$RC $(nlines "$NL")" "8 2" "(C9) a session that got work done first hit a new limit → pushed"
limit_run "${LIMIT/\"api_error\":\"usage_limit_reached\",/}"
assert_eq "$RC" "8" "(C9) recognised by the documented message alone"
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" bash "$RUN" dispatch run-validate 61 >/dev/null 2>&1
assert_eq "$(is_there "$ST/usage-limit")" "no" "(C9) a finished session ends the limit"
# known-bad: a temporary 429 is not a usage limit → an ordinary failure, claim kept
NIGHT_SHIFT_STATE_DIR="$ST" bash "$SCRIPT_DIR/loop_state.sh" set-phase 61 implement
limit_run '{"is_error":true,"api_error_status":429,"total_cost_usd":0,"result":"API Error: Server is temporarily limiting requests (not your usage limit)"}'
assert_eq "$RC $(is_there "$SIM/claimed") $(is_there "$ST/usage-limit")" "1 yes no" "(C9) temporary 429 → rc 1, claimed, no wait"

# (C-fail) full failure-path drive: red gate → retry ladder → escalation → terminal no-op.
# Validate never greens (SIM_FAIL_VALIDATE=1): plan+impl+val → red×1 (reimpl) →
# val → red×2 (replan) → impl+val → red×3 (escalate) → noop. Second run is pure noop.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
ST_CF="$WORK/sim-c-fail"; mkdir -p "$ST_CF"
STATE_CF="$WORK/state-c-fail"
TL_CF="$WORK/tl-c-fail"; NLOG_CF="$WORK/nlog-c-fail"; : > "$TL_CF"; : > "$NLOG_CF"
RC=0
OUT_CF="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$STATE_CF" \
            FAKE_LABELS="ready-for-agent" SIM_STATE="$ST_CF" TIMELINE="$TL_CF" \
            SIM_MODE=1 SIM_FAIL_VALIDATE=1 SIM_N=61 SIM_SLUG=foo SIM_ROOT="$R" \
            NOTIFY_LOG="$NLOG_CF" NIGHT_SHIFT_NOTIFY="$BIN/notify" \
            NIGHT_SHIFT_MAX_ATTEMPTS=3 \
            bash "$RUN" run 61 2>&1)" || RC=$?
tl_cf="$(cat "$TL_CF")"
nlog_cf="$(cat "$NLOG_CF")"
assert_eq "$RC" "0" "(C-fail) failure drive → exit 0"
assert_contains "$OUT_CF" "done: #61" "(C-fail) reaches terminal done"
assert_not_contains "$tl_cf" "issue comment" "(C-fail) a red gate is not reported as blocked"
# exactly one escalation notify
assert_eq "$(printf '%s\n' "$nlog_cf" | grep -c 'notify')" "1" "(C-fail) exactly one notify call"
assert_contains "$nlog_cf" "fail"     "(C-fail) notify level=fail"
assert_contains "$nlog_cf" "validate" "(C-fail) notify message contains phase"
assert_contains "$nlog_cf" "3"        "(C-fail) notify message contains attempt count (3)"
# escalated marker persists across the run
assert_eq "$(NIGHT_SHIFT_STATE_DIR="$STATE_CF" bash "$SCRIPT_DIR/loop_state.sh" get-escalated 61)" \
          "1" "(C-fail) escalated=1 persists after run"
# retry order: retry-reimplement (/implement) fires before retry-replan (/plan)
first_val_ln="$(awk '/args=\/validate /{print NR; exit}' "$TL_CF")"
first_retry_cmd="$(awk -v n="$first_val_ln" 'NR>n && /args=\//{ print; exit }' "$TL_CF")"
assert_contains "$first_retry_cmd" "/implement" "(C-fail) first retry after red gate is /implement (retry-reimplement)"
replan_line="$(awk -v n="$first_val_ln" 'NR>n && /args=\/plan /{ print; exit }' "$TL_CF")"
assert_contains "$replan_line" "/plan" "(C-fail) retry-replan (/plan) fires during ladder"
after_replan="$(awk '/args=\/plan /{p++; next} p==2 && /args=\//{print; exit}' "$TL_CF")"
assert_contains "$after_replan" "/implement" "(C-fail) the new plan is implemented before it is validated"
# the task has no worktree here, so its plan must not be committed on the clone's own branch
assert_eq "$(git -C "$R" rev-list --count HEAD)" "1" "(C-fail) no commit on the clone's own branch"
# second run is a pure no-op: claim → noop (ESCALATED=1) → release; no new notify
OUT_CF2="$(NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$STATE_CF" \
              FAKE_LABELS="ready-for-agent" SIM_STATE="$ST_CF" \
              NOTIFY_LOG="$NLOG_CF" NIGHT_SHIFT_NOTIFY="$BIN/notify" \
              bash "$RUN" run 61 2>&1)"
assert_contains "$OUT_CF2" "done: #61" "(C-fail) second run → done (noop)"
assert_eq "$(cat "$NLOG_CF" | grep -c 'notify')" "1" "(C-fail) no second notify on re-run"

# (C-lost) a re-plan written under another name costs one attempt and no further session: the old
# plan is not implemented again, the next step is the escalation.
R="$(mkrepo)"; git -C "$R" branch feat/61-foo
ST="$WORK/sim-c-lost"; mkdir -p "$ST"; TL="$WORK/tl-c-lost"; NL="$WORK/nlog-c-lost"; : > "$TL"; : > "$NL"
RC=0
NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-c-lost" FAKE_LABELS="ready-for-agent" \
  SIM_STATE="$ST" TIMELINE="$TL" SIM_MODE=1 SIM_FAIL_VALIDATE=1 SIM_LOSE_REPLAN=1 SIM_N=61 SIM_SLUG=foo \
  SIM_ROOT="$R" NOTIFY_LOG="$NL" NIGHT_SHIFT_NOTIFY="$BIN/notify" \
  bash "$RUN" run 61 >/dev/null 2>&1 || RC=$?
assert_eq "$RC" "0" "(C-lost) drive → exit 0"
assert_eq "$(sed -n 's/.*args=\/\([a-z]*\) .*/\1/p' "$TL" | tr '\n' ' ')" \
          "plan implement validate implement validate plan " "(C-lost) no session after the lost re-plan"
assert_eq "$(nlines "$NL")" "1" "(C-lost) one escalation"

# =============================================================================
# Slice V — spawner version floor: the binary the SCRIPT resolves, not the shell's alias
# =============================================================================
# The default `claude` resolved through PATH to a root-owned npm-global 1.0.8 while
# the operator's ~/.bashrc alias ran 2.1.269 — aliases are invisible to scripts and
# cron (retroactive: claude-path-floor).

# (V1) known-good: check-claude prints "<path> <version> (floor <min>)", rc 0.
RC=0; out="$(bash "$RUN" check-claude 2>&1)" || RC=$?
assert_eq "$RC" 0 "(V1) check-claude rc 0 at the default floor"
assert_contains "$out" "$BIN/claude 2.1.269" "(V1) names the resolved path and version"
assert_contains "$out" "floor 2.1.83" "(V1) names the floor"

# (V2) known-bad: a stale spawner is refused BEFORE any phase is spawned — rc exactly 5
# (126/127 would mean the script itself never ran: a forged flip).
R="$(mktemp -d "$WORK/disp-stale.XXXXXX")"
ST="$WORK/state-v2"; CLOG="$WORK/clog-v2"; : > "$CLOG"
RC=0; err="$(FAKE_CLAUDE_VERSION=1.0.8 NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" CLAUDE_LOG="$CLOG" \
  bash "$RUN" dispatch run-plan 61 2>&1)" || RC=$?
assert_eq "$RC" 5 "(V2) stale spawner exits 5"
assert_contains "$err" "$BIN/claude" "(V2) names the resolved path"
assert_contains "$err" "1.0.8"       "(V2) names the observed version"
assert_contains "$err" "2.1.83"      "(V2) names the floor"
assert_contains "$err" "NIGHT_SHIFT_CLAUDE" "(V2) names the remedy"
assert_not_contains "$(cat "$CLOG")" "args=/plan" "(V2) no phase spawned on a stale spawner"

# (V3) the floor is a parameter, not a hardcode: lowering it admits the same binary.
RC=0; FAKE_CLAUDE_VERSION=1.0.8 NIGHT_SHIFT_CLAUDE_MIN=1.0.0 bash "$RUN" check-claude >/dev/null 2>&1 || RC=$?
assert_eq "$RC" 0 "(V3) NIGHT_SHIFT_CLAUDE_MIN=1.0.0 admits 1.0.8"

# (V4) a spawner that cannot run at all → rc 5, names it.
RC=0; err="$(NIGHT_SHIFT_CLAUDE="$WORK/no-such-claude" bash "$RUN" check-claude 2>&1)" || RC=$?
assert_eq "$RC" 5 "(V4) unrunnable spawner exits 5"
assert_contains "$err" "$WORK/no-such-claude" "(V4) names the unrunnable path"

# (V4b) present but broken (no --version, exits 3) on the DISPATCH path → rc 5 with the
# message, not a silent errexit/pipefail abort with the binary's rc 3. (check-claude runs
# the probe inside a command substitution, where errexit is not inherited, so it cannot
# tell the two apart — dispatch calls the probe in the main shell and can.)
printf '#!/usr/bin/env bash\nexit 3\n' > "$WORK/broken-claude"; chmod +x "$WORK/broken-claude"
R="$(mktemp -d "$WORK/disp-broken.XXXXXX")"; ST="$WORK/state-v4b"
RC=0; err="$(NIGHT_SHIFT_CLAUDE="$WORK/broken-claude" NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$ST" \
  bash "$RUN" dispatch run-plan 61 2>&1)" || RC=$?
assert_eq "$RC" 5 "(V4b) broken spawner exits 5 on dispatch (not 3: the script refused, the binary did not abort it)"
assert_contains "$err" "unrunnable" "(V4b) names the binary as unrunnable"

# (V5) default resolution prefers ~/.claude/local/claude over PATH …
H="$WORK/home-v5"; mkdir -p "$H/.claude/local"; cp "$BIN/claude" "$H/.claude/local/claude"
RC=0; out="$(env -u NIGHT_SHIFT_CLAUDE HOME="$H" PATH="$BIN:$PATH" bash "$RUN" check-claude 2>&1)" || RC=$?
assert_eq "$RC" 0 "(V5) default resolution rc 0"
assert_contains "$out" "$H/.claude/local/claude 2.1.269" "(V5) default prefers the local install over PATH"

# (V6) … and falls back to PATH when there is no local install.
RC=0; out="$(env -u NIGHT_SHIFT_CLAUDE HOME="$WORK/home-empty" PATH="$BIN:$PATH" bash "$RUN" check-claude 2>&1)" || RC=$?
assert_eq "$RC" 0 "(V6) PATH fallback rc 0"
assert_contains "$out" "$BIN/claude 2.1.269" "(V6) falls back to the PATH claude"

# (V7) signed out → rc 5 naming the remedy, and run() refuses before it claims.
RC=0; err="$(FAKE_AUTH_RC=1 bash "$RUN" check-claude 2>&1)" || RC=$?
assert_eq "$RC" 5 "(V7) signed-out spawner exits 5"
assert_contains "$err" "auth login" "(V7) names the remedy"
R="$(mktemp -d "$WORK/v7.XXXXXX")"; TL="$WORK/tl-v7"; : > "$TL"
RC=0; FAKE_AUTH_RC=1 NIGHT_SHIFT_ROOT="$R" NIGHT_SHIFT_STATE_DIR="$WORK/state-v7" FAKE_LABELS="ready-for-agent" \
  TIMELINE="$TL" bash "$RUN" run 61 >/dev/null 2>&1 || RC=$?
assert_eq "$RC" 5 "(V7) run exits 5 when signed out"
assert_not_contains "$(cat "$TL")" "issue edit" "(V7) nothing claimed"

# --- summary -----------------------------------------------------------------
if [ "$FAILURES" -eq 0 ]; then
  echo "All tests passed."
else
  echo "$FAILURES test(s) failed."
fi
exit "$FAILURES"
