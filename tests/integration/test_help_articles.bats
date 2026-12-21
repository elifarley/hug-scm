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

# --- Dispatcher selection: hermetic fake Hug layouts -----------------------
# Copy the dispatcher into a temporary git-config/bin so its sibling
# lib/python/.venv lookup stays inside the fixture; a developer venv in
# PROJECT_ROOT can then never bypass the stubs. Prepending the fake bin to
# PATH keeps the real hug/git binaries while routing `git hughelp` to the
# copied dispatcher.

# The dispatcher asks the interpreter whether the search extra is importable
# (`python -c 'import thefuzz'`) before it trusts the venv for topic search.
# Both stubs answer that probe with HUG_STUB_VENV_PROBE_RC — the probe's EXIT
# CODE, so 1 models a venv built before cards asked for `--extra search` — and
# print nothing for it; only the real invocations print `VENV [...]`.
# LESSON: the variable first carried the name ..._HAS_EXTRA while holding an
# exit code, so `HAS_EXTRA=1` read as "has it" and meant "lacks it".
_venv_python_stub() {
  local path="$1" exit_code="${2:-0}"
  if [[ "$exit_code" -eq 0 ]]; then
    cat > "$path" << 'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-c" ]]; then exit "${HUG_STUB_VENV_PROBE_RC:-0}"; fi
printf 'VENV'
printf ' [%s]' "$@"
printf '\n'
EOF
  else
    cat > "$path" << EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-c" ]]; then exit "\${HUG_STUB_VENV_PROBE_RC:-0}"; fi
exit $exit_code
EOF
  fi
  chmod +x "$path"
}

_make_hug_layout() {
  local name="$1" mode="${2:-none}" exit_code="${3:-0}"
  local root="$TEST_TEMP_DIR/$name"
  mkdir -p "$root/git-config/bin" "$root/git-config/lib/python"
  cp "$PROJECT_ROOT/git-config/bin/git-hughelp" "$root/git-config/bin/git-hughelp"
  chmod +x "$root/git-config/bin/git-hughelp"
  case "$mode" in
  venv)
    mkdir -p "$root/git-config/lib/python/.venv/bin"
    _venv_python_stub "$root/git-config/lib/python/.venv/bin/python" "$exit_code"
    ;;
  dangling)
    mkdir -p "$root/git-config/lib/python/.venv/bin"
    ln -s /nonexistent/python "$root/git-config/lib/python/.venv/bin/python"
    ;;
  nonexec)
    mkdir -p "$root/git-config/lib/python/.venv/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$root/git-config/lib/python/.venv/bin/python"
    chmod 644 "$root/git-config/lib/python/.venv/bin/python"
    ;;
  esac
  printf '%s\n' "$root"
}

_make_uv_stub() {
  local name="$1" exit_code="$2"
  local dir="$TEST_TEMP_DIR/$name"
  mkdir -p "$dir"
  cat > "$dir/uv" << EOF
#!/usr/bin/env bash
printf 'UV'
printf ' [%s]' "\$@"
printf '\n'
exit $exit_code
EOF
  chmod +x "$dir/uv"
  printf '%s\n' "$dir"
}

_assert_card_failure() {
  local root="$1" status="$2" message="$3" uv_code="${4:-9}"
  local uvstub
  uvstub=$(_make_uv_stub "uv-stub-${status}-${uv_code}" "$uv_code")
  run -"$status" --separate-stderr env PATH="$uvstub:$root/git-config/bin:$PATH" hug help fetch
  assert_failure "$status"
  assert_equal "$stderr" "$message"
  refute_output --partial "Commands starting with"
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

@test "dispatcher prefers an executable sibling venv without invoking uv" {
  cd "$TEST_TEMP_DIR"
  local root uvstub
  root=$(_make_hug_layout venv-root venv)
  uvstub=$(_make_uv_stub uv-fail 9)
  run env PATH="$uvstub:$root/git-config/bin:$PATH" hug help '!undo last commit' --explain
  assert_success
  assert_output --partial "VENV [$root/git-config/bin/../lib/python/help_search.py] [!] [undo last commit] [--explain]"
  refute_output --partial "UV"
  run env PATH="$uvstub:$root/git-config/bin:$PATH" hug help fetch
  assert_success
  assert_output --partial "VENV [$root/git-config/bin/../lib/python/help_search.py] [card] [--] [fetch]"
  refute_output --partial "UV"
}

@test "dispatcher falls back to uv with the search extra for topics and cards" {
  cd "$TEST_TEMP_DIR"
  local root uvstub
  root=$(_make_hug_layout no-venv none)
  uvstub=$(_make_uv_stub uv-ok 0)
  run env PATH="$uvstub:$root/git-config/bin:$PATH" hug help /branch --explain
  assert_success
  assert_output --partial "UV [run] [--directory] [$root/git-config/bin/../lib/python] [--extra] [search] [help_search.py] [/] [branch] [--explain]"
  run env PATH="$uvstub:$root/git-config/bin:$PATH" hug help fetch
  assert_success
  assert_output --partial "UV [run] [--directory] [$root/git-config/bin/../lib/python] [--extra] [search] [help_search.py] [card] [--] [fetch]"
}

@test "dangling or non-executable sibling interpreter selects uv" {
  cd "$TEST_TEMP_DIR"
  local uvstub dangling nonexec
  uvstub=$(_make_uv_stub uv-ok 0)
  dangling=$(_make_hug_layout dangling-root dangling)
  run env PATH="$uvstub:$dangling/git-config/bin:$PATH" hug help :worktree
  assert_success
  assert_output --partial "UV [run] [--directory] [$dangling/git-config/bin/../lib/python] [--extra] [search] [help_search.py] [:] [worktree]"
  nonexec=$(_make_hug_layout nonexec-root nonexec)
  run env PATH="$uvstub:$nonexec/git-config/bin:$PATH" hug help :worktree
  assert_success
  assert_output --partial "UV [run] [--directory] [$nonexec/git-config/bin/../lib/python] [--extra] [search] [help_search.py] [:] [worktree]"
}

@test "direct interpreter card failures stay loud without the uv install hint" {
  cd "$TEST_TEMP_DIR"
  local root
  root=$(_make_hug_layout direct-1 venv 1)
  _assert_card_failure "$root" 1 "hug: help card environment failure for 'fetch' (rc=1)."
  root=$(_make_hug_layout direct-3 venv 3)
  _assert_card_failure "$root" 3 "hug: help card failed (rc=3): fetch"
  root=$(_make_hug_layout direct-127 venv 127)
  _assert_card_failure "$root" 127 "hug: help card failed (rc=127): fetch"
}

# Value: protects=topic-search ranking on a sibling venv that lacks the search extra: it goes through uv, which syncs the extra, instead of running on the fallback matcher forever; fails_when=the launcher trusts any executable .venv/bin/python for the scoring sigils; why_new=the dispatcher table covered a working venv and a missing one, never an incomplete one; seam=none; no_claim=that a real uv sync adds the extra (uv is stubbed here)
@test "dispatcher routes topic search on a venv without the search extra through uv" {
  cd "$TEST_TEMP_DIR"
  local root uvstub
  root=$(_make_hug_layout stale-uv-root venv)
  uvstub=$(_make_uv_stub uv-repairs 0)
  run env HUG_STUB_VENV_PROBE_RC=1 PATH="$uvstub:$root/git-config/bin:$PATH" hug help /branch
  assert_success
  assert_output --partial "UV [run] [--directory] [$root/git-config/bin/../lib/python] [--extra] [search] [help_search.py] [/] [branch]"
  refute_output --partial "VENV ["
}

# Value: protects=help cards on a machine whose sibling venv lacks the search extra and whose uv cannot sync it (offline): they keep coming from the venv; fails_when=cards are routed through uv whenever the extra is missing, so a failing uv takes the cards down with it; why_new=cards never fuzzy-score, so the extra is no reason to take the working interpreter away from them; seam=none; no_claim=article rendering (the same launcher array serves it, not exercised here)
@test "a sibling venv without the search extra still serves cards when uv fails" {
  cd "$TEST_TEMP_DIR"
  local root uvstub
  root=$(_make_hug_layout stale-card-root venv)
  # uv fails the way an offline sync of the missing extra would.
  uvstub=$(_make_uv_stub uv-offline 9)
  run env HUG_STUB_VENV_PROBE_RC=1 PATH="$uvstub:$root/git-config/bin:$PATH" hug help fetch
  assert_success
  assert_output --partial "VENV [$root/git-config/bin/../lib/python/help_search.py] [card] [--] [fetch]"
  refute_output --partial "UV"
}

# Value: protects=help articles in the situation of the test above (a venv without the search extra, uv failing): they are read, not ranked, so the extra is no reason to route them through uv; fails_when=the `:` sigil is served by the scoring launcher; why_new=the first cut of the incomplete-venv fix shared one launcher between the scoring and the reading arms; seam=none; no_claim=article typo suggestions (they run on the fallback matcher while the extra is missing)
@test "a sibling venv without the search extra still serves articles when uv fails" {
  cd "$TEST_TEMP_DIR"
  local root uvstub
  root=$(_make_hug_layout stale-article-root venv)
  uvstub=$(_make_uv_stub uv-offline-article 9)
  run env HUG_STUB_VENV_PROBE_RC=1 PATH="$uvstub:$root/git-config/bin:$PATH" hug help :hug-101
  assert_success
  assert_output --partial "VENV [$root/git-config/bin/../lib/python/help_search.py] [:] [hug-101]"
  refute_output --partial "UV"
}

# Value: protects=topic search on a venv without the search extra and no uv keeps answering and says that it degraded; fails_when=the fallback-matcher notice is dropped, or printed for cards; why_new=the silent degradation had no test; seam=none; no_claim=ranking quality on the real fallback scorer (both interpreters are stubs)
@test "a sibling venv without the search extra and no uv warns for topic search only" {
  cd "$TEST_TEMP_DIR"
  # Precondition for the "no uv" PATH built below: uv must not live in the
  # system directories either — a distro-packaged /usr/bin/uv would silently
  # turn this into the uv-routed arm and flip both assertions.
  if env PATH=/usr/bin:/bin bash -c 'command -v uv' > /dev/null 2>&1; then
    skip "uv is installed under /usr/bin or /bin; the no-uv arm cannot be built"
  fi
  local root
  root=$(_make_hug_layout stale-nouv-root venv)
  # A PATH without uv: only this checkout's hug, the fake bin and system tools.
  local no_uv_path="$PROJECT_ROOT/bin:$root/git-config/bin:/usr/bin:/bin"
  run --separate-stderr env HUG_STUB_VENV_PROBE_RC=1 PATH="$no_uv_path" hug help /branch
  assert_success
  assert_output --partial "VENV [$root/git-config/bin/../lib/python/help_search.py] [/] [branch]"
  assert_stderr --partial "hug: '$root/git-config/bin/../lib/python/.venv' lacks the search extra"
  run --separate-stderr env HUG_STUB_VENV_PROBE_RC=1 PATH="$no_uv_path" hug help fetch
  assert_success
  assert_output --partial "VENV [$root/git-config/bin/../lib/python/help_search.py] [card] [--] [fetch]"
  refute_stderr --partial "lacks the search extra"
}

@test "card miss reaches the prefix listing and a failing sigil keeps its status" {
  cd "$TEST_TEMP_DIR"
  local root uvstub
  uvstub=$(_make_uv_stub uv-should-not-run 9)
  root=$(_make_hug_layout miss-root venv 4)
  run env PATH="$uvstub:$root/git-config/bin:$PATH" hug help zzz
  assert_success
  assert_output --partial "Commands starting with 'zzz':"
  assert_output --partial "(none)"
  root=$(_make_hug_layout sigil-root venv 7)
  run -7 --separate-stderr env PATH="$uvstub:$root/git-config/bin:$PATH" hug help /branch
  assert_failure 7
  [[ -z "$output" ]]
}

@test "hug help fetch with failing uv (rc=1) fails loud: environment failure" {
  cd "$TEST_TEMP_DIR"
  local root
  root=$(_make_hug_layout no-venv-1 none)
  _assert_card_failure "$root" 1 "hug: help card environment failure for 'fetch' (rc=1)." 1
}

@test "hug help fetch with uv-missing stub (rc=127) fails loud: install hint" {
  cd "$TEST_TEMP_DIR"
  local root
  root=$(_make_hug_layout no-venv-127 none)
  _assert_card_failure "$root" 127 "hug: uv is required for 'hug help fetch'. Install: curl -LsSf https://astral.sh/uv/install.sh | sh" 127
}

@test "hug help fetch with crashing uv (rc=3) fails loud: card failed" {
  cd "$TEST_TEMP_DIR"
  local root
  root=$(_make_hug_layout no-venv-3 none)
  _assert_card_failure "$root" 3 "hug: help card failed (rc=3): fetch" 3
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
