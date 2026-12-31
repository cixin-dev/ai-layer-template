# AI Layer Machinery

The **single source of project-agnostic harness machinery** — rules, commands, skills, and
examples that tell Claude Code how to think, work, and verify. Version-controlled here,
synced to user scope (`~/.claude/`), so every repo gets the same machinery without per-repo
copies that drift.

## Ownership split

| What | Where it lives | Owned by |
|------|----------------|----------|
| Project-agnostic machinery (commands + skills) | This repo; commands + skills symlinked to `~/.claude/` via `sync.sh` | This repo |
| Project-specific context (`GLOSSARY.md`, `docs/adr/`, `CLAUDE.md` "Project specifics", `.agents/`) | Each downstream repo, versioned with its code | That repo |

`CLAUDE.md` and `examples/` are not synced — copy them into each downstream repo manually. Because `sync.sh` creates symlinks (not copies), edits to already-linked skills and commands are visible in `~/.claude/` instantly; re-run `sync.sh` only to pick up new or renamed items. You don't have to remember when: a `SessionStart` hook (`harness_freshness.sh`, ADR-0029) warns in every session when a source checkout is behind its upstream, off its default branch or dirty, a link dangles, a hook copy is stale, or the `claude` on PATH is not the local install your shell alias runs (scripts and cron get the PATH one).

> **Note:** This repo self-applies this pattern — its own `GLOSSARY.md`, `docs/adr/`, and `.agents/` are the machinery's project-specific context, versioned alongside the machinery itself.

## What's an AI Layer?

`CLAUDE.md` + `.claude/commands/` + `.claude/skills/` + `examples/`. It's a code asset:
versioned, reviewable in PRs, shareable across a team. Improving it once protects everyone
who uses it afterward.

## The core ideas

- **Smart Zone** — an agent does its best work in roughly the first ~100k tokens; design
  the workflow to stay there. One job per session, `/clear` over compaction, files as the
  only durable memory.
- **PIV Loop** — Plan → Implement → Validate, each in a fresh session, with a written plan
  as the only handoff between phases.
- **System Evolution** — when a bug slips through, fix the AI Layer (not just the code) so
  the class of problem can't recur. Each fix compounds.
- **Verification-led / TDD gate** — define how you'll verify before you build; small
  vertical tracer-bullet slices over big horizontal passes.

These live in [`CLAUDE.md`](CLAUDE.md) and the skills under
[`.claude/skills/`](.claude/skills/).

## Layout

```
ai-layer-template/
├── CLAUDE.md                       # always-loaded rules: Smart Zone, PIV Loop,
│                                   #   System Evolution, Conventions
├── .claude/
│   ├── commands/
│   │   ├── plan.md                 # PIV: Plan phase
│   │   ├── implement.md            # PIV: Implement phase
│   │   ├── validate.md             # PIV: Validate phase (full gate + E2E)
│   │   ├── clean-worktree.md       # teardown after a PR merges
│   │   ├── dashboard.md            # read-only overview of worktrees + Night Shift
│   │   └── retroactive.md          # System Evolution: improve the AI Layer
│   ├── hooks/
│   │   ├── validate_gate.py        # Stop hook: blocks session end on red gate
│   │   ├── security_guard.py       # PreToolUse hook: deny .env access, recursive
│   │   │                           #   deletes, opaque execution, dangerous pushes
│   │   ├── harness_freshness.sh    # SessionStart hook: warns when user scope is stale
│   │   ├── notify.sh               # PASS/FAIL notifications (bell + optional push)
│   │   └── notify.local.conf.example
│   ├── settings.shared.json        # shared agent settings
│   ├── validate.sh                 # this repo's gate script (project-specific,
│   │                               #   not synced); each project writes its own
│   └── skills/
│       ├── piv-loop/SKILL.md
│       ├── strategic-planning/SKILL.md
│       ├── system-evolution/SKILL.md
│       └── tdd-gate/SKILL.md
├── examples/
│   ├── deep-module-pattern.md      # on-demand context: a pattern to mirror
│   └── hooks/                      # concrete hook specializations (reference only)
│       ├── README.md
│       ├── stop_validate.py
│       ├── post_tool_use_lint.py
│       └── security_guard.py
├── scripts/                        # tests sit beside these as *.test.sh
│   ├── sync.sh                     # symlink machinery + wire hooks into ~/.claude/
│   ├── unsync.sh                   # inverse of sync.sh — clean teardown
│   ├── piv_check.sh                # gate: plan is the first commit, report exists
│   ├── exec_bit_check.sh           # gate: every tracked *.sh is executable
│   ├── command_args_check.sh       # gate: no bare $0, $1 in command/skill files
│   ├── worktree_path.sh            # resolve a worktree by exact branch
│   ├── loop_state.sh               # Night Shift per-task state store
│   └── night_shift_{loop,run,decide}.sh   # Night Shift loop, executor, decider
└── README.md
```

## Sync

From a checkout of this repo:

```bash
# Preview (changes nothing):
bash scripts/sync.sh --dry-run

# Apply:
bash scripts/sync.sh
```

`sync.sh` symlinks each owned skill and command into `~/.claude/{skills,commands}/`, copies each
hook into `~/.claude/hooks/` (so hooks survive an unmounted share, ADR-0012), and **additively
wires the three hook entries into `~/.claude/settings.json`** (writes a `.bak`
first; idempotent; never removes your existing keys; falls back to printing a manual snippet
if `python3` is missing or the file is unparseable). Run once after cloning; re-run after
pulling updates to pick up new or renamed items. Real files at a skill or command path are warned
and skipped, never overwritten; a hook copy that differs from this repo's is overwritten with a
warning.

To reverse the install:

```bash
# Preview (changes nothing):
bash scripts/unsync.sh --dry-run

# Apply:
bash scripts/unsync.sh
```

`unsync.sh` is the exact inverse of `sync.sh`: it removes only the symlinks pointing into this
repo, removes the copied hook files, and either restores `~/.claude/settings.json` from its
`.bak` backup or surgically removes the three hook entries. User files, real directories, and
upstream symlinks are never touched. Safe to run repeatedly — idempotent.

The **validate gate** (`validate_gate.py`) is a `Stop` hook that runs your project's
`.claude/validate.sh` on session end and blocks completion on failure. It **fails open** when
`.claude/validate.sh` is absent, so it is harmless in any project that hasn't opted in. Each
project writes its own `.claude/validate.sh` (not synced — project-specific, like `CLAUDE.md`'s
Project specifics section).

The **freshness check** (`harness_freshness.sh`) is a `SessionStart` hook that resolves the
symlinks in `~/.claude/{commands,skills}` to their source checkouts and prints one line per
finding — behind upstream (fetches at most once a day, fails open offline), off the default
branch or dirty, a dangling link, a hook copy that differs from its source, a PATH `claude` that
is not `~/.claude/local/claude`, a skill that calls a missing or user-invoked skill. Silent when fresh;
never blocks a session. `bash .claude/hooks/harness_freshness.sh --strict` reproduces it by hand
with exit 1 on any finding (ADR-0029).

> **Migrating from `install.sh`?** The old installer left real file copies in `~/.claude/`.
> Run `bash scripts/sync.sh --dry-run` to see what will be skipped, remove those paths, then
> run `bash scripts/sync.sh`.

> **Note:** the workflow also uses skills that are not vendored here: `grill-with-docs`,
> `to-spec`, `to-tickets` and `handoff`, plus the shared ones they call (`grilling`,
> `domain-modeling`, `codebase-design`). They come from Matt Pocock's skills repo. Symlink each
> one you need by hand into `~/.claude/skills/` (ADR-0007, ADR-0030); don't run that repo's own
> link installer, which also links skills this setup keeps out (ADR-0029).

## Enabling the Night Shift (the push dial)

The whole Night Shift has a **single on-switch**: graduating `git push` from `ask` to
`allow`. Until you flip it, every push pauses for your approval — the human checkpoint.

The shared posture ships **un-graduated** (`.claude/settings.shared.json` keeps
`Bash(git push *)` on `ask`) and `sync.sh` never auto-graduates it, so enabling unattended
push is always your deliberate act. To graduate, edit your **live**
`~/.claude/settings.json` and move that one entry from `ask` to `allow`:

```jsonc
"permissions": {
  "allow": [ "Bash(git push *)" ],   // ← moved here to enable the Night Shift
  "ask":   [ /* git push removed */ ]
}
```

A re-`sync` will not spring it back to `ask` — the merge is graduation-aware (ADR-0017).
To turn the Night Shift back off, move the entry back to `ask`.

Graduating benign push does **not** relax the hard floor: force-push and
push-to-the-default-branch stay denied in every mode by `.claude/hooks/security_guard.py`
(ADR-0020), which is independent of this dial. Confirm the floor with
`bash scripts/security_guard.test.sh`.

## After syncing

In each downstream repo:

1. Copy `CLAUDE.md` and `examples/` from this repo into the downstream repo (they are not
   synced by `sync.sh`). Fill in the **Project specifics** section of `CLAUDE.md` (stack,
   verify commands, architecture, known footguns). Add a `GLOSSARY.md` (domain terms) and
   `docs/adr/` (architecture decisions). Keep it lean. Version-control all of this with
   the repo's code.
2. Add project-specific patterns to that repo's `examples/` as conventions emerge.
3. Write `.claude/validate.sh` that runs your project's verify commands — the global
   `validate_gate` `Stop` hook will run it automatically on session end.
4. Use the loop: `/plan` in a fresh session → `/implement <plan>` in another fresh session
   → `/validate <plan>` in a third session → review → `/retroactive` whenever something
   slips through.

The machinery itself is stack-neutral — no `package.json`, `tsconfig`, or `pyproject.toml`.
Each project supplies its own verify commands; the AI Layer stays portable.
