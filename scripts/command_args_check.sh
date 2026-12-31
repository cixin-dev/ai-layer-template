#!/usr/bin/env bash
# command_args_check.sh — no bare $<digit> in a command or skill file.
#
# Claude Code replaces $0, $1, … in these files with the invocation's arguments before Claude sees
# the text. /clean-worktree shipped an awk lookup using $0: `/clean-worktree 121` got substr(121,10),
# which matches nothing and exits 0, so the cleanup was skipped as "no worktree". Pasting the line
# into a shell, or running the command without an argument, shows nothing wrong.
#
# Not caught: a literal $ARGUMENTS in prose, which looks the same as an intended one.
set -euo pipefail

if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "[command-args-check] not a git repo; skipping" >&2
  exit 0
fi

# Exactly one backslash escapes the token, so none or two and more are findings. --untracked: catch
# a new file before its first commit.
rc=0
hits="$(git grep --untracked -nE '(^|[^\\]|\\\\)\$[0-9]' -- \
  '.claude/commands/*.md' '.claude/skills/*.md')" || rc=$?

case "$rc" in
  0)
    echo "FAIL: bare \$<digit> in a command or skill file:"
    printf '%s\n' "$hits" | sed 's/^/  /'
    echo "  Claude Code replaces it with an argument of the invocation."
    echo "  Meant as an argument: write \$ARGUMENTS[N]. Meant literally: reword without it, or escape it as \\\$0."
    exit 1 ;;
  1) echo "command-args check passed (no bare \$<digit> in command or skill files)." ;;
  *) echo "[command-args-check] git grep failed (rc=$rc); nothing was checked" >&2; exit 2 ;;
esac
