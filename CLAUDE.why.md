# Why `CLAUDE.md` exists — sidecar note (maintainer-facing, not loaded by Claude)

`CLAUDE.md` in this repo contains one active line plus a pointer comment:

```
@AGENTS.md
```

## The problem it solves

Claude Code only auto-loads `AGENTS.md` as project instructions since v2.1.277
(Sept 2026), and only as a fallback when no `CLAUDE.md` exists anywhere up the
directory tree. A confirmed, still-open bug vetoes that fallback for **every
repo under `$HOME` whenever `~/.claude/CLAUDE.md` exists** — which is this
machine's setup (user memory symlinked at `/home/ecc/.claude/CLAUDE.md`, all
repos under `/home/ecc/src/`).

- Bug: [anthropics/claude-code#103458](https://github.com/anthropics/claude-code/issues/103458) —
  "[Bug] AGENTS.md ignored under home directory when ~/.claude/CLAUDE.md exists"
- Root cause (source-level, per the issue): the `cc-plugin-agents-md` builtin's
  ancestor walk counts the *user-memory* `~/.claude/CLAUDE.md` as a project
  `CLAUDE.md` — `register.ts` tests `files.length > 0`, dropping the
  `kind: 'user'` distinction the plugin's own README promises to honor.
- Confirmed on this machine on 2026-11-14, Claude Code 2.1.317: a headless
  probe in `~/src/hub` (cwd under `$HOME`) printed the bug's exact veto line:
  `$.fs.ancestors (cc-plugin-agents-md): CLAUDE.md, .claude/CLAUDE.md, CLAUDE.local.md found 1 of 4 directories`
  The veto applies identically to every `/home/ecc/src/*` repo, including this one.
- The `@AGENTS.md` import channel is core harness behavior and bypasses the
  buggy plugin veto entirely. Proven pattern: `~/src/hub` and
  `~/src/llm-prompting` sessions receive `AGENTS.md` through it.

## Why the import, and not touching `~/.claude/CLAUDE.md`

`/home/ecc/.claude/CLAUDE.md` is the global user-memory file shared by all
projects (symlink into `~/src/llm-prompting/agentic-coding/`) — it must stay.
The `@AGENTS.md` import is the workaround the bug reporter himself uses; it
works on every Claude Code version, gateway/profile, and adds no duplicate
content (the harness skips an AGENTS.md it already loaded).

## When this file (and `CLAUDE.md`) can be deleted

Once [anthropics/claude-code#103458](https://github.com/anthropics/claude-code/issues/103458)
is fixed AND this machine runs a version carrying the fix, verify native
loading from THIS repo, then remove both files:

```
cd /home/ecc/src/hug-scm && mv CLAUDE.md /tmp/CLAUDE.md.bak
claude -p "Reply with the first H1 heading of your project instructions, nothing else."
# expect: the first heading of this repo's AGENTS.md
```

If the probe answers correctly (or the session banner shows
`no CLAUDE.md found; AGENTS.md loaded: …`), the bug is fixed here — delete
`CLAUDE.md`, this sidecar, and the `/tmp` backup.
