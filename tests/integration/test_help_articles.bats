#!/usr/bin/env bats
# End-to-end tests for `hug help :<article>` sigil.
#
# DESIGN NOTE: The `:` sigil routes through git-hughelp → hughelp_dispatch() →
# list_articles() / render_article() / suggest_articles(). These tests cover all
# user-visible behaviors: listing, rendering, pipe-safety (stdout/stderr split),
# typo-suggestion, exit codes, and the top-level tip line.
#
# STDOUT/STDERR CONTRACT (see AGENTS.md "Stdout/Stderr Discipline"):
#   - stdout = machine-consumable data (slug lines, markdown body)
#   - stderr = human-facing chatter (headers, tips, error messages)
#
# The pipe-safety tests enforce this contract by redirecting stderr to /dev/null
# and asserting that only data lines survive.
#
# LESSON: When verifying typo suggestions, choose a slug whose edit-distance
# to the target falls below the fuzzy-match threshold (≥60 ratio). `:hug-tst`
# is too distant from `:hug-101` (no suggestion rendered); `:hug-10` is close
# enough to trigger "Did you mean". Always probe actual CLI output before writing
# assertion strings.

load ../test_helper

setup() {
  require_hug
  # Articles live in git-config/lib/python/articles/ — checked into the repo.
  # Tests run against the production :hug-101 article; no isolated repo needed
  # because `hug help :` does not operate on the working tree.
  TEST_TEMP_DIR=$(create_temp_repo_dir)
  mkdir -p "$TEST_TEMP_DIR"
}

teardown() {
  rm -rf "$TEST_TEMP_DIR"
}

# --- Listing (hug help :) ---

@test "hug help : lists hug-101 article" {
  cd "$TEST_TEMP_DIR"
  run hug help :
  assert_success
  # Slug + summary land on combined output (BATS merges stdout + stderr).
  assert_output --partial ":hug-101"
  assert_output --partial "Quickstart"
}

@test "hug help : header lands on stderr (stdout-only is pipe-safe)" {
  cd "$TEST_TEMP_DIR"
  # Redirect stderr away; only stdout data should survive.
  # The "── Articles" decorative header must NOT appear on stdout.
  run bash -c "hug help : 2>/dev/null"
  assert_success
  refute_output --partial "── Articles"
  # But the slug line must still reach stdout.
  assert_output --partial ":hug-101"
}

# --- Rendering (hug help :hug-101) ---

@test "hug help :hug-101 renders the article" {
  cd "$TEST_TEMP_DIR"
  run hug help :hug-101
  assert_success
  # Tight match: "# Hug 101" only appears on the body's H1, not in listing output,
  # so this unambiguously confirms the article body was rendered (not just a slug).
  assert_output --partial "# Hug 101"
  # Stable probe: "humane CLI on top of Git" is from the intro paragraph,
  # far less likely to change during content edits than section headings.
  assert_output --partial "humane CLI on top of Git"
}

@test "hug help :hug-101 is pipe-safe (raw markdown when not TTY)" {
  cd "$TEST_TEMP_DIR"
  # Piping stdout forces non-TTY mode → render_article emits raw markdown.
  # The H1 heading must be the very first heading line.
  run bash -c "hug help :hug-101 | grep -E '^# ' | head -1"
  assert_success
  assert_output --partial "# Hug 101"
}

# --- Typo suggestion (hug help :<near-miss>) ---

@test "hug help :<near-miss> exits 1 and suggests the closest article" {
  cd "$TEST_TEMP_DIR"
  # `:hug-10` is a clear typo for `:hug-101`: one digit short, fuzzy ratio ≥ 60.
  # LESSON: `:hug-tst` does NOT trigger suggestions (ratio < 60); always
  # pick a near-miss slug that demonstrably shares a long common prefix.
  run hug help :hug-10
  assert_failure
  assert_output --partial "no article named"
  assert_output --partial ":hug-101"
}

# --- No-suggestion path (hug help :<unrelated>) ---

@test "hug help :<totally-unrelated> exits 1 with no suggestions" {
  cd "$TEST_TEMP_DIR"
  # Slug has nothing in common with any article → fuzzy ratio < 60 → no "Did you mean".
  run hug help :zzzzzzzzzz
  assert_failure
  assert_output --partial "no article named"
  refute_output --partial "Did you mean"
}

# --- Top-level tip (hug help) ---

@test "hug help mentions : sigil in top-level topic-search section" {
  cd "$TEST_TEMP_DIR"
  run hug help
  assert_success
  # The top-level help must advertise the : sigil so users can discover articles.
  assert_output --partial "hug help :"
}

# --- Docs smoke (#292 PR-B Task 10): help surface reachable end-to-end ---
#
# Covers the four entry points the doc perimeter depends on. `-h` is the
# tested help form: the long `--help` form is intercepted by the parent-spec
# dispatcher rule 2 (git exec → man git-<cmd> routing) — documented behavior,
# not a regression (see tests/unit/test_pathspec_conformance.bats
# "--help via dispatcher hits git man routing").

@test "docs smoke: hug help and hug help : are reachable and non-empty" {
  cd "$TEST_TEMP_DIR"
  run hug help
  assert_success
  [[ -n "$output" ]]
  run hug help :
  assert_success
  [[ -n "$output" ]]
  # The listing must carry the pathspec article alongside the others.
  assert_output --partial ":pathspec"
}

@test "docs smoke: hug sla -h shows USAGE and the PATH FILTERING pointer" {
  # The hug dispatcher itself demands a repo before delegating (the
  # statusbase script would answer -h from any cwd, but it never gets the
  # chance) — so smoke-test from inside one.
  git init -q "$TEST_TEMP_DIR"
  cd "$TEST_TEMP_DIR"
  # sl/sla have no binaries of their own: this help text is served by
  # git-statusbase's show_help (reached via the gitconfig aliases
  # `sl = statusbase -uno` / `sla = statusbase --long`).
  run hug sla -h
  assert_success
  assert_output --partial "USAGE"
  assert_output --partial "PATH FILTERING"
  assert_output --partial "hug help :pathspec"
}

@test "docs smoke: hug help :pathspec serves the contract article" {
  cd "$TEST_TEMP_DIR"
  run hug help :pathspec
  assert_success
  # H1 confirms the article body rendered (not just a listing slug line).
  assert_output --partial "# Pathspecs"
  # Canonical first example is pinned in the article opener.
  assert_output --partial "hug sla -- '*.md'"
  # The env-var escape hatch is deliberately NOT documented (spec §7).
  refute_output --partial "HUG_INTERACTIVE_FILE_SELECTION"
}

# --- Exact-name chain (Task 4): script → registry card → alias → listing ---

@test "hug help fetch renders the registry card, not git's man page" {
  cd "$TEST_TEMP_DIR"
  run hug help fetch
  assert_success
  assert_output --partial "git passthrough"
  assert_output --partial "Full flags: git help fetch"
  refute_output --partial "Commands starting with"
  refute_output --partial "GIT-FETCH"
}

@test "hug help bs renders the card (7th registry entry)" {
  cd "$TEST_TEMP_DIR"
  run hug help bs
  assert_success
  assert_output --partial "(git alias)"
  # Card renders the registry description with its original capitalization.
  assert_output --partial "Switch back"
  refute_output --partial "Commands starting with"
}

@test "hug help brr keeps alias fall-through + listing" {
  cd "$TEST_TEMP_DIR"
  run hug help brr
  assert_success
  assert_output --partial "aliased to"
  assert_output --partial "Commands starting with"
}

@test "hug help -h never renders a card or argparse usage" {
  cd "$TEST_TEMP_DIR"
  run hug help -h
  assert_success
  refute_output --partial "git passthrough"
  refute_output --partial "usage: help_search.py"
}

@test "hug help zzz keeps the prefix listing" {
  cd "$TEST_TEMP_DIR"
  run hug help zzz
  assert_success
  assert_output --partial "(none)"
}

# --- Registry search-layer pins (spec "BATS integration" rows that landed
# --- as follow-up polish, elifarley/hug-scm#341). The card rows above pin
# --- the exact-name chain; these pin the OTHER discovery surfaces the
# --- registry feeds: keyword search, category pages, and script precedence.

@test "hug help /fetch surfaces the fetch family via keyword search" {
  cd "$TEST_TEMP_DIR"
  run hug help /fetch
  assert_success
  # Registry rows must be searchable, not just card-addressable — the
  # corpus pins this at pytest level; this is the e2e pin.
  assert_output --partial "hug fetch"
  assert_output --partial "hug tpull"
}

@test "hug help bpullr renders the card, not git's raw pull banner" {
  cd "$TEST_TEMP_DIR"
  run hug help bpullr
  assert_success
  assert_output --partial "(git alias)"
  assert_output --partial "Full flags: git help pull"
  # git's own `git pull -h` banner ("usage: git pull ...") must never leak
  # through the card path — that leak is the regression this row guards.
  refute_output --partial "usage: git pull"
  refute_output --partial "Commands starting with"
}

@test "hug help @push-pull interleaves scripts and registry rows in one run" {
  cd "$TEST_TEMP_DIR"
  # Data lines go to stdout (stdout/stderr discipline); drop stderr so
  # line-order assertions see only the command list. LESSON: go through
  # `run` — assert_success reads $output, which a bare command substitution
  # never sets (crashes under bats' `set -u`).
  run bash -c "hug help '@push-pull' 2>/dev/null"
  assert_success
  local bp bpr fe bpush_line
  # ^-anchored (2-space indent): descriptions on OTHER lines mention these
  # names too (fetch's prose says "hug bpullr") — an unanchored grep would
  # capture two line numbers and wreck the arithmetic below.
  bp="$(grep -n '^  hug bpull  ' <<< "$output" | cut -d: -f1)"
  bpr="$(grep -n '^  hug bpullr ' <<< "$output" | cut -d: -f1)"
  fe="$(grep -n '^  hug fetch ' <<< "$output" | cut -d: -f1)"
  bpush_line="$(grep -n '^  hug bpush ' <<< "$output" | cut -d: -f1)"
  # All four present...
  [[ -n "$bp" && -n "$bpr" && -n "$fe" && -n "$bpush_line" ]]
  # ...and in ONE alphabetical run: the script row bpush sits between the
  # registry rows bpullr and fetch — no script-block-then-registry-block split.
  ((bp < bpr && bpr < bpush_line && bpush_line < fe))
  # Kind markers explain why -h differs across the run.
  assert_output --partial "(git passthrough)"
  assert_output --partial "(git alias)"
}

@test "hug help bpush is unaffected by the registry (script precedence)" {
  cd "$TEST_TEMP_DIR"
  run hug help bpush
  assert_success
  # Script help, not a card: the bpush one-liner shows, no registry markers.
  assert_output --partial "hug bpush: Push the current branch"
  refute_output --partial "git passthrough"
  refute_output --partial "Full flags:"
}

# --- Loud card arms pinned at the bash layer (spec Integration 2): a stub
# --- `uv` first on PATH simulates launcher outcomes without touching the
# --- real toolchain. Every arm must be LOUD — none may fall through to the
# --- alias/listing output, which is what a miss (rc=4) alone is allowed.

@test "hug help fetch with failing uv (rc=1) fails loud: environment failure" {
  cd "$TEST_TEMP_DIR"
  local stub="$TEST_TEMP_DIR/stub-uv-1"
  mkdir -p "$stub"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$stub/uv"
  chmod +x "$stub/uv"
  run env PATH="$stub:$PATH" hug help fetch
  assert_failure
  assert_output --partial "help card environment failure"
  refute_output --partial "Commands starting with"
}

@test "hug help fetch with uv-missing stub (rc=127) fails loud: install hint" {
  cd "$TEST_TEMP_DIR"
  local stub="$TEST_TEMP_DIR/stub-uv-127"
  mkdir -p "$stub"
  printf '#!/usr/bin/env bash\nexit 127\n' > "$stub/uv"
  chmod +x "$stub/uv"
  run env PATH="$stub:$PATH" hug help fetch
  assert_failure
  assert_output --partial "uv is required"
  refute_output --partial "Commands starting with"
}

@test "hug help fetch with crashing uv (rc=3) fails loud: card failed" {
  cd "$TEST_TEMP_DIR"
  local stub="$TEST_TEMP_DIR/stub-uv-3"
  mkdir -p "$stub"
  printf '#!/usr/bin/env bash\nexit 3\n' > "$stub/uv"
  chmod +x "$stub/uv"
  run env PATH="$stub:$PATH" hug help fetch
  assert_failure
  assert_output --partial "help card failed (rc=3)"
  refute_output --partial "Commands starting with"
}

@test "hug help s still hits the script help (precedence)" {
  cd "$TEST_TEMP_DIR"
  run hug help s
  assert_success
  refute_output --partial "git passthrough"
}

# Names that are BOTH a hug script and a git alias: branch ① wins and ③ must
# stay suppressed (the pre-chain elif did this for free; the standalone ③ if
# needs the guard). Count the help blocks — the duplicate is the same script
# help re-printed via the alias chain, not an "aliased to" notice.
@test "hug help wtwp shows script help exactly once when name is script AND alias" {
  cd "$TEST_TEMP_DIR"
  run hug help wtwp
  assert_success
  assert_output --partial "List worktrees filtered by exact branch names"
  local usage_blocks
  usage_blocks="$(grep -c 'USAGE:' <<< "$output" || true)"
  assert_equal "$usage_blocks" "1"
  # Listing still follows a script hit (unchanged legacy behavior).
  assert_output --partial "Commands starting with 'wtwp':"
}
