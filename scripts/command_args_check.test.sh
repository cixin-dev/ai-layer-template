#!/usr/bin/env bash
# Test seam for command_args_check.sh: known-good and known-bad command files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CHECK="$SCRIPT_DIR/command_args_check.sh"

TMPDIR_ROOT="$(mktemp -d /tmp/cmdargstest.XXXXXX)"
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

FAILURES=0

# expect <rc> <path> <line> <description>: one file in a fresh repo, left untracked because a new
# command must be caught before its first commit.
expect() {
  local want="$1" path="$2" line="$3" desc="$4" dir rc=0 out
  dir="$(mktemp -d "$TMPDIR_ROOT/repo.XXXXXX")"
  git -C "$dir" init -q -b main
  mkdir -p "$dir/$(dirname "$path")"
  printf 'intro\n%s\n' "$line" > "$dir/$path"
  out="$(cd "$dir" && bash "$CHECK" 2>&1)" || rc=$?
  if [ "$rc" -ne "$want" ]; then
    echo "FAIL: $desc (want rc $want, got $rc): $out"
    FAILURES=$((FAILURES + 1))
  elif [ "$want" -eq 1 ] && ! grep -qF "$path:2:" <<< "$out"; then
    echo "FAIL: $desc (did not name $path:2): $out"
    FAILURES=$((FAILURES + 1))
  fi
}

CMD=.claude/commands/x.md

# --- known-bad: Claude Code replaces these with an argument ---
expect 1 "$CMD"                    'awk "{print substr($0,10)}"' 'awk code with $0'
expect 1 "$CMD"                    '$1 starts the line'          '$1 at the start of a line'
expect 1 "$CMD"                    'path \\$0'                   'a doubled backslash does not escape'
expect 1 .claude/skills/a/SKILL.md 'costs $5'                    'a price in a skill'

# --- known-good: left alone, or meant to be an argument ---
expect 0 "$CMD"                    '**Input**: $ARGUMENTS'       '$ARGUMENTS'
expect 0 "$CMD"                    'first: $ARGUMENTS[0]'        '$ARGUMENTS[N]'
expect 0 "$CMD"                    'costs \$5'                   'an escaped $5'
expect 0 "$CMD"                    '"$HOME/x" "$f" ${V:-1}'      'shell variables'
expect 0 docs/notes.md             'awk "{print $1}"'            'a file Claude Code does not render'

# --- not a git repo → skip ---
rc=0; (cd "$TMPDIR_ROOT" && bash "$CHECK" > /dev/null 2>&1) || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "FAIL: non-git dir should skip (rc 0), got rc=$rc"
  FAILURES=$((FAILURES + 1))
fi

# --- a search that breaks is not a pass ---
mkdir "$TMPDIR_ROOT/bin"
printf '#!/usr/bin/env bash\n[ "$1" = rev-parse ] && exit 0\nexit 128\n' > "$TMPDIR_ROOT/bin/git"
chmod +x "$TMPDIR_ROOT/bin/git"
rc=0; (cd "$TMPDIR_ROOT" && PATH="$TMPDIR_ROOT/bin:$PATH" bash "$CHECK" > /dev/null 2>&1) || rc=$?
if [ "$rc" -ne 2 ]; then
  echo "FAIL: a failing git grep should exit 2, got rc=$rc"
  FAILURES=$((FAILURES + 1))
fi

if [ "$FAILURES" -eq 0 ]; then
  echo "All tests passed."
else
  echo "$FAILURES test(s) failed."
fi
exit "$FAILURES"
