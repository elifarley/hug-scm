#!/usr/bin/env bats
# Lib tests for hug-git-rebase plan/render helpers and the in-progress guard.

load '../test_helper'
load '../../git-config/lib/hug-common'
load '../../git-config/lib/hug-git-kit'

setup() {
  require_hug
  TEST_REPO=$(create_test_repo_with_history)
  cd "$TEST_REPO"
  # Build a tiny history: main has 1 commit; create a feature with 1 more.
  git checkout -q -b feature
  echo "feature" > feature.txt
  git add feature.txt
  git commit -q -m "feature commit"
  git checkout -q main
  export HUG_FAKE_CLOCK=946684800
}

teardown() {
  cleanup_test_repo
}

# Resolve HUG_HOME for child shells (BATS subshells don't inherit it).
_HUG_HOME="${HUG_HOME:-$(hug rev-parse --hug-home 2> /dev/null)}"

# -----------------------------------------------------------------------------
# rb_assert_no_rebase_in_progress — D7 guard
# -----------------------------------------------------------------------------

@test "rb_assert_no_rebase_in_progress: passes when no rebase state exists" {
  run rb_assert_no_rebase_in_progress
  assert_success
}

@test "rb_assert_no_rebase_in_progress: blocks on rebase-merge backend" {
  mkdir -p "$(git rev-parse --git-path rebase-merge)"
  run rb_assert_no_rebase_in_progress
  assert_failure
  assert_output --partial "A rebase is already in progress"
}

@test "rb_assert_no_rebase_in_progress: blocks on rebase-apply backend" {
  # The rebasing marker is what Git itself writes for an apply-backend rebase
  # (a bare rebase-apply dir is a contradictory state — see the inspection
  # test below), so the synthetic fixture must include it.
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  : > "$apply_dir/rebasing"
  run rb_assert_no_rebase_in_progress
  assert_failure
  assert_output --partial "A rebase is already in progress"
  assert_output --partial "hug rbc"
  assert_output --partial "hug rba"
  rm -rf "$apply_dir"
}

@test "rb_assert_no_rebase_in_progress: apply backend with applying marker points at git am" {
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  : > "$apply_dir/applying"
  run rb_assert_no_rebase_in_progress
  assert_failure
  assert_output --partial "git am --continue"
  assert_output --partial "git am --abort"
  refute_output --partial "hug rbc"
  rm -rf "$apply_dir"
}

@test "rb_assert_no_rebase_in_progress: markerless apply dir reports the state dir and git status" {
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  run rb_assert_no_rebase_in_progress
  assert_failure
  assert_output --partial "$apply_dir"
  assert_output --partial "git status"
  refute_output --partial "hug rbc"
  rm -rf "$apply_dir"
}

@test "rb_assert_no_rebase_in_progress: metadata lookup failure blocks with an error" {
  # A broken GIT_DIR makes the shared `git rev-parse --git-path` lookup fail;
  # rb must refuse to run (and never create a backup) rather than treat the
  # unreadable state as "no rebase in progress".
  GIT_DIR="$BATS_TEST_TMPDIR/no-such-git" run rb_assert_no_rebase_in_progress
  assert_failure
  assert_output --partial "git status"
}

@test "rebase_read_stop: query failure returns 1 with a diagnostic" {
  # The documented contract: return 1 ONLY for genuine query failures, and
  # Task 2 branches on that code. A broken GIT_DIR fails the unmerged-index
  # query (and the metadata lookups behind it) before any classification
  # happens, so the reader must report — not classify. Called BARE (not via
  # `run`) so the filled array stays visible to these assertions.
  declare -A stop=()
  local status=0
  { GIT_DIR="$BATS_TEST_TMPDIR/no-such-git" rebase_read_stop "$BATS_TEST_TMPDIR/failure-unmerged" stop; } \
    2> "$BATS_TEST_TMPDIR/reader.err" || status=$?
  [[ "$status" -eq 1 ]]
  grep -q "Cannot read" "$BATS_TEST_TMPDIR/reader.err"
  # Nothing classified: the array keeps only its reset defaults.
  [[ -z "${stop[kind]:-}" ]]
  [[ ${stop[verified_step]} == false ]]
}

@test "rb_assert_no_rebase_in_progress: error mentions rbc and rba" {
  mkdir -p "$(git rev-parse --git-path rebase-merge)"
  run rb_assert_no_rebase_in_progress
  assert_failure
  assert_output --partial "hug rbc"
  assert_output --partial "hug rba"
}

# -----------------------------------------------------------------------------
# rb_build_plan — pure structuring
# -----------------------------------------------------------------------------

@test "rb_build_plan: warn-tier when backup is on" {
  git checkout -q feature
  run rb_build_plan main feature false
  assert_success
  # Output is a set of VAR=value lines we eval in the caller. Check tier + auth.
  assert_output --partial "RB_PLAN_TIER=warn"
  assert_output --partial "RB_PLAN_AUTH_FLAG=-y"
  assert_output --partial "RB_PLAN_WILL_BACKUP=true"
  assert_output --partial "RB_PLAN_NUM_COMMITS=1"
  git checkout -q main
}

@test "rb_build_plan: danger-tier when --no-backup" {
  git checkout -q feature
  run rb_build_plan main feature true
  assert_success
  assert_output --partial "RB_PLAN_TIER=danger"
  assert_output --partial "RB_PLAN_AUTH_FLAG=-f"
  assert_output --partial "RB_PLAN_WILL_BACKUP=false"
  git checkout -q main
}

@test "rb_build_plan: resolves a backup name matching the new format" {
  git checkout -q feature
  run rb_build_plan main feature false
  assert_success
  assert_output --partial "RB_PLAN_BACKUP_NAME=hug-backups/2000-01/01-0000.feature"
  git checkout -q main
}

# -----------------------------------------------------------------------------
# rb_render_plan — stderr discipline + quiet
#
# ENG-REVIEW CODEX #6: every subshell MUST source hug-common + hug-git-kit
# before calling rb_build_plan / rb_render_plan. A bare `bash -c "source
# <(rb_build_plan …)"` won't have the functions.
# -----------------------------------------------------------------------------

@test "rb_render_plan: writes nothing to stdout" {
  # Source helpers, build+eval the plan, render with stderr suppressed.
  # stdout must be empty (stdout discipline).
  run bash -c "
    . '$_HUG_HOME/git-config/lib/hug-common'
    . '$_HUG_HOME/git-config/lib/hug-git-kit'
    cd '$TEST_REPO'
    eval \"\$(rb_build_plan main feature false)\"
    rb_render_plan 2>/dev/null
  "
  assert_success
  assert_output ""
}

@test "rb_render_plan: includes backup disposition and auth hint" {
  run bash -c "
    . '$_HUG_HOME/git-config/lib/hug-common'
    . '$_HUG_HOME/git-config/lib/hug-git-kit'
    cd '$TEST_REPO'
    eval \"\$(rb_build_plan main feature false)\"
    rb_render_plan 2>&1
  "
  assert_success
  assert_output --partial "backup"
  assert_output --partial "-y"
}

@test "rb_render_plan: silent when HUG_QUIET=T" {
  # HUG_QUIET must be exported BEFORE the subshell so rb_render_plan sees it.
  HUG_QUIET=T run bash -c "
    . '$_HUG_HOME/git-config/lib/hug-common'
    . '$_HUG_HOME/git-config/lib/hug-git-kit'
    cd '$TEST_REPO'
    eval \"\$(rb_build_plan main feature false)\"
    rb_render_plan 2>&1
  "
  assert_success
  assert_output ""
}

# -----------------------------------------------------------------------------
# rebase_read_stop — stop-state reader (elifarley/hug-scm#362, Task 1)
#
# The reader must describe the rebase paused in the INVOKING worktree: a
# linked worktree has its own per-worktree rebase state and index, so a call
# from its subdirectory must see that worktree's stop while the primary
# checkout of the same repository reports none.
# -----------------------------------------------------------------------------

# Build a diverging main/side-state pair (conflicting versions of first.txt
# on top of a shared nested/anchor), create the linked checkout with
# `hug wtc side-state -y`, and echo the linked worktree path. The caller
# pauses the rebase itself so the exit status is asserted at the call site.
_side_state_linked_checkout() {
  git checkout -q main
  printf 'base\n' > first.txt
  mkdir -p nested
  printf 'anchor\n' > nested/anchor
  git add first.txt nested/anchor
  git commit -q -m "base files"
  git checkout -q -b side-state
  printf 'side\n' > first.txt
  git commit -q -am "side version"
  git checkout -q main
  printf 'main\n' > first.txt
  git commit -q -am "main version"

  hug wtc side-state -y > /dev/null 2>&1
  local linked
  linked=$(hug wtl --path-only side-state)
  if [[ -z "$linked" || ! -d "$linked/nested" ]]; then
    echo "fixture: linked checkout missing nested/ at '$linked'" >&2
    return 1
  fi
  printf '%s\n' "$linked"
}

# Pause a merge-backend rebase in $1/nested; fails the caller when Git does
# not stop with a conflict (exit 1 + CONFLICT output), so reader assertions
# never run against an accidentally completed rebase.
_pause_side_state_rebase() {
  local linked="$1"
  run git -C "$linked/nested" rebase --merge main
  if [[ "$status" -ne 1 ]]; then
    echo "fixture: expected rebase exit 1, got $status" >&2
    return 1
  fi
  if [[ "$output" != *"CONFLICT"* ]]; then
    echo "fixture: rebase did not report a conflict" >&2
    return 1
  fi
}

# Independent isolated repo at $1 with a paused merge-backend rebase whose
# stage 3 blob carries content $2. Everything runs through `git -C` so the
# caller may pass a root containing spaces or newlines.
_stop_fixture_repo() {
  local root="$1" blob="$2"
  git init -q --initial-branch=main "$root"
  git -C "$root" config user.email "test@hug-scm.test"
  git -C "$root" config user.name "Hug Test"
  printf 'base\n' > "$root/first.txt"
  mkdir -p "$root/nested"
  printf 'anchor\n' > "$root/nested/anchor"
  git -C "$root" add first.txt nested/anchor
  git -C "$root" commit -q -m "base files"
  git -C "$root" checkout -q -b side
  printf '%s\n' "$blob" > "$root/first.txt"
  git -C "$root" commit -q -am "side version"
  git -C "$root" checkout -q main
  printf 'main\n' > "$root/first.txt"
  git -C "$root" commit -q -am "main version"
  git -C "$root" checkout -q side
  git -C "$root/nested" rebase --merge main > /dev/null 2>&1 || true
  # git-path may answer relative to the queried directory, so the existence
  # check must run from THAT directory (same rule the reader itself follows).
  (
    cd -- "$root/nested" || exit 1
    [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  )
}

@test "rebase_read_stop: reads the linked worktree's stop; primary checkout sees none" {
  local linked
  linked=$(_side_state_linked_checkout)
  _pause_side_state_rebase "$linked"

  declare -A stop=()
  git -C "$linked" ls-files -u -z > "$BATS_TEST_TMPDIR/expected"
  (
    cd -- "$linked/nested"
    rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop
    [[ ${stop[kind]} == replay ]]
    [[ ${stop[action]} == pick ]]
    [[ ${stop[verified_step]} == true ]]
    [[ ${stop[oid]} == "$(git rev-parse REBASE_HEAD)" ]]
    cmp "$BATS_TEST_TMPDIR/unmerged" "$BATS_TEST_TMPDIR/expected"
  )
  (
    cd -- "$TEST_REPO"
    rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop
    [[ ${stop[kind]} == none && ! -s "$BATS_TEST_TMPDIR/unmerged" ]]
  )
}

@test "rb_assert_no_rebase_in_progress: blocks from the linked worktree's nested subdir" {
  local linked
  linked=$(_side_state_linked_checkout)
  git -C "$linked/nested" rebase --merge main > /dev/null 2>&1 || true

  run bash -c "
    . '$_HUG_HOME/git-config/lib/hug-common'
    . '$_HUG_HOME/git-config/lib/hug-git-kit'
    cd '$linked/nested' || exit 9
    rb_assert_no_rebase_in_progress
  "
  assert_failure
  assert_output --partial "A rebase is already in progress"
}

@test "rebase_read_stop: newline-rooted repos stay isolated under relative Git overrides" {
  # Two INDEPENDENT repos, one named with embedded newlines, each with a
  # paused rebase and a different stage 3 blob. The fixture-local `.git`
  # symlink in the parent points at repo/.git, so a Git call that moves to
  # the second repo's root while keeping GIT_DIR=../.git re-resolves the
  # relative override against the new CWD and silently reads the FIRST
  # repo's state. The differing stage 3 blob pins the reader to the
  # invocation directory.
  local parent="$BATS_TEST_TMPDIR/stop-isolation"
  rm -rf "$parent"
  mkdir -p "$parent"
  local weird=$'repo\n\n'
  _stop_fixture_repo "$parent/repo" sideA
  _stop_fixture_repo "$parent/$weird" sideB
  ln -s "repo/.git" "$parent/.git"

  local blob_a blob_b
  blob_a=$(git -C "$parent/repo" rev-parse :3:first.txt)
  blob_b=$(git -C "$parent/$weird" rev-parse :3:first.txt)
  [[ -n "$blob_a" && -n "$blob_b" && "$blob_a" != "$blob_b" ]]

  local snap="$BATS_TEST_TMPDIR/isolation-unmerged"
  declare -A stop=()
  (
    cd -- "$parent/$weird/nested"
    rebase_read_stop "$snap" stop
    [[ ${stop[kind]} == replay ]]
    [[ ${stop[verified_step]} == true ]]
    [[ $(tr '\0' '\n' < "$snap" | awk '$3 == 3 { print $2 }') == "$blob_b" ]]
  )
  (
    cd -- "$parent/$weird/nested"
    GIT_DIR=../.git GIT_WORK_TREE=.. rebase_read_stop "$snap" stop
    [[ ${stop[kind]} == replay ]]
    [[ $(tr '\0' '\n' < "$snap" | awk '$3 == 3 { print $2 }') == "$blob_b" ]]
    [[ $(tr '\0' '\n' < "$snap" | awk '$3 == 3 { print $2 }') != "$blob_a" ]]
  )
}

@test "rebase_read_stop: apply backend with rebasing marker classifies apply-rebase" {
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  : > "$apply_dir/rebasing"
  declare -A stop=()
  { rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop; } 2> /dev/null
  [[ ${stop[kind]} == apply-rebase ]]
  [[ ${stop[verified_step]} == false ]]
  [[ ${stop[drop_empty]} == false ]]
  rm -rf "$apply_dir"
}

@test "rebase_read_stop: apply backend with applying marker classifies am" {
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  : > "$apply_dir/applying"
  declare -A stop=()
  { rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop; } 2> /dev/null
  [[ ${stop[kind]} == am ]]
  rm -rf "$apply_dir"
}

@test "rebase_read_stop: apply backend without markers requires inspection" {
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  declare -A stop=()
  { rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop; } 2> "$BATS_TEST_TMPDIR/reader.err"
  [[ ${stop[kind]} == unsupported ]]
  grep -q "$apply_dir" "$BATS_TEST_TMPDIR/reader.err"
  grep -q "git status" "$BATS_TEST_TMPDIR/reader.err"
  rm -rf "$apply_dir"
}

@test "rebase_read_stop: contradictory apply markers require inspection" {
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  : > "$apply_dir/rebasing"
  : > "$apply_dir/applying"
  declare -A stop=()
  { rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop; } 2> "$BATS_TEST_TMPDIR/reader.err"
  [[ ${stop[kind]} == unsupported ]]
  grep -q "git status" "$BATS_TEST_TMPDIR/reader.err"
  rm -rf "$apply_dir"
}

@test "rebase_read_stop: both backend directories require manual inspection" {
  # A failed `git am -3` started inside a paused rebase leaves both state
  # directories behind; the sequencer cannot be classified there.
  local merge_dir apply_dir
  merge_dir=$(git rev-parse --git-path rebase-merge)
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$merge_dir" "$apply_dir"
  declare -A stop=()
  { rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop; } 2> "$BATS_TEST_TMPDIR/reader.err"
  [[ ${stop[kind]} == unsupported ]]
  grep -q "$apply_dir" "$BATS_TEST_TMPDIR/reader.err"
  grep -q "git status" "$BATS_TEST_TMPDIR/reader.err"
  rm -rf "$merge_dir" "$apply_dir"
}

@test "rebase_read_stop: normalizes abbreviated todo actions; deliberate stays manual" {
  # Synthetic merge-backend state with abbreviated todo spellings: `p` is an
  # eligible replay action, `b` a deliberate stop. The metadata here is
  # unverifiable (no real sequencer wrote it), so BOTH classify manual-rebase
  # — but the reported action must be the normalized long form, never the
  # raw token.
  local merge_dir
  merge_dir=$(git rev-parse --git-path rebase-merge)
  mkdir -p "$merge_dir"
  printf 'p %s side\n' "$(git rev-parse HEAD)" > "$merge_dir/done"
  declare -A stop=()
  rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop
  [[ ${stop[action]} == pick ]]
  [[ ${stop[kind]} == manual-rebase ]]
  [[ ${stop[verified_step]} == false ]]

  printf 'b\n' > "$merge_dir/done"
  rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop
  [[ ${stop[action]} == break ]]
  [[ ${stop[kind]} == manual-rebase ]]
  rm -rf "$merge_dir"
}

@test "rebase_read_stop: standalone operation markers classify; conflicts need inspection" {
  local mh cp rv
  mh=$(git rev-parse --git-path MERGE_HEAD)
  cp=$(git rev-parse --git-path CHERRY_PICK_HEAD)
  rv=$(git rev-parse --git-path REVERT_HEAD)

  declare -A stop=()
  : > "$mh"
  rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop
  [[ ${stop[kind]} == merge ]]
  rm -f "$mh"

  : > "$cp"
  rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop
  [[ ${stop[kind]} == cherry-pick ]]
  rm -f "$cp"

  : > "$rv"
  rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop
  [[ ${stop[kind]} == revert ]]
  rm -f "$rv"

  : > "$mh"
  : > "$cp"
  { rebase_read_stop "$BATS_TEST_TMPDIR/unmerged" stop; } 2> "$BATS_TEST_TMPDIR/reader.err"
  [[ ${stop[kind]} == unsupported ]]
  grep -q "git status" "$BATS_TEST_TMPDIR/reader.err"
  rm -f "$mh" "$cp"
}

@test "rbc_select_entries: parses records with invalid-UTF-8 path bytes under UTF-8 locales" {
  # Git index paths are arbitrary bytes. Probed on bash 5.2: under a UTF-8
  # locale `read` DROPS a record whose path ends in an invalid byte (0xc3)
  # — silently, with rc 0 — so a dry-run would omit the conflict. The
  # parser must be byte-safe (LC_ALL=C) in every locale, including C.UTF-8.
  local snap="$BATS_TEST_TMPDIR/odd-bytes-snapshot"
  local oid=0123456789012345678901234567890123456789
  {
    printf '100644 %s 1\tp\xc3\0' "$oid"
    printf '100644 %s 2\tp\xc3\0' "$oid"
    printf '100644 %s 3\tp\xc3\0' "$oid"
  } > "$snap"

  declare -a paths=() modes=() oids=()
  LC_ALL=C.UTF-8 rbc_select_entries "$snap" 3 40 paths modes oids
  [[ ${#paths[@]} -eq 1 ]]
  [[ ${paths[0]} == $'p\xc3' ]]
  [[ ${modes[0]} == 100644 && ${oids[0]} == "$oid" ]]

  # The same snapshot under LC_ALL=C keeps working (baseline equivalence).
  declare -a cpaths=() cmodes=() coids=()
  LC_ALL=C rbc_select_entries "$snap" 2 40 cpaths cmodes coids
  [[ ${#cpaths[@]} -eq 1 && ${cpaths[0]} == $'p\xc3' ]]
}

@test "rbc_select_entries: a nonempty snapshot that yields no paths is an operational error" {
  # The fail-closed guard backstops the read loop's documented blind spot:
  # `read -d ''` drops a final record lacking its trailing NUL, so a
  # nonempty snapshot can yield zero paths. The guard must refuse (never
  # silently proceed with an empty resolution set).
  local snap="$BATS_TEST_TMPDIR/truncated-snapshot"
  local oid=0123456789012345678901234567890123456789
  printf '100644 %s 3\tfirst.txt' "$oid" > "$snap"

  declare -a paths=() modes=() oids=()
  run rbc_select_entries "$snap" 1 40 paths modes oids
  assert_failure
  assert_output --partial "no paths recovered"
  [[ ${#paths[@]} -eq 0 ]]
}

@test "rbc_paths_guidance: root-anchored literal magic; the pasted hint stages exactly the conflicted path" {
  # Value: protects=the `hug a -- <paths>` guidance renderer's pathspec
  #   contract (_rbc_paths_guidance): root-anchored `:(top,literal)` magic
  #   per path;
  #   fails_when=the renderer drops the magic and quotes bare paths: a
  #   conflicted file literally named `*.txt` glob-matches an untracked
  #   `extra.txt` (staging it into the replayed commit via the printed
  #   `hug rbc`), and pasting the hint from a subdirectory fails to stage
  #   a root-level file (both reviewer-verified live on Git 2.43/2.56);
  #   why_new=no prior test executed the EMITTED guidance command — every
  #   earlier row asserted only its wording;
  #   seam=none; no_claim=does not pin hug a's own pathspec passthrough
  #   beyond the forwarded arguments.
  local oid=0123456789012345678901234567890123456789
  declare -a conflicted=('*.txt')
  local rendered
  rendered=$(_rbc_paths_guidance conflicted)
  # %q escapes the magic's parens/comma and the glob byte; the PASTED form
  # must unescape to exactly the root-anchored literal pathspec.
  local unescaped
  unescaped=$(eval "printf '%s' $rendered")
  [[ "$unescaped" == ":(top,literal)*.txt" ]]

  # Paste the rendered hint verbatim into a real repository — from a
  # SUBDIRECTORY, with an untracked decoy the bare path would glob-match.
  git init -q "$BATS_TEST_TMPDIR/repo"
  git -C "$BATS_TEST_TMPDIR/repo" config user.email t@t
  git -C "$BATS_TEST_TMPDIR/repo" config user.name t
  printf 'star\n' > "$BATS_TEST_TMPDIR/repo/*.txt"
  git -C "$BATS_TEST_TMPDIR/repo" add '*.txt'
  git -C "$BATS_TEST_TMPDIR/repo" commit -qm star
  printf 'decoy\n' > "$BATS_TEST_TMPDIR/repo/extra.txt"
  # The conflicted worktree file carries unresolved edits (what the user is
  # staging): a modification, not the committed blob.
  printf 'conflicted\n' >> "$BATS_TEST_TMPDIR/repo/*.txt"
  mkdir -p "$BATS_TEST_TMPDIR/repo/nested"

  bash -c "cd '$BATS_TEST_TMPDIR/repo/nested' && hug a -- $rendered"

  [[ "$(git -C "$BATS_TEST_TMPDIR/repo" diff --cached --name-only)" == "*.txt" ]]
  # The decoy stays untracked — the literal magic must not have glob-matched it.
  [[ "$(git -C "$BATS_TEST_TMPDIR/repo" status --porcelain -- extra.txt)" == "?? "* ]]
}

@test "rbc_resolve: an rc 2 without the advanced signal breaks the loop (no native-2 re-entry)" {
  # The batch loop must repeat ONLY on the resolver's explicit advanced
  # signal, never on a raw rc 2: a NATIVE exit status 2 from any other
  # path (plain-mode git propagation) would otherwise re-enter the loop
  # and re-resolve against a state that did not advance. Stub: two plain
  # rc-2 returns (no signal) then a 0 — the loop must break after ONE call.
  _RBC_STUB_CALLS=0
  _rbc_resolve_once() {
    _RBC_STUB_CALLS=$((_RBC_STUB_CALLS + 1))
    ((_RBC_STUB_CALLS <= 2)) && return 2
    return 0
  }
  local rc=0
  rbc_resolve current false false || rc=$?
  [[ "$rc" -eq 2 ]]
  [[ "$_RBC_STUB_CALLS" -eq 1 ]]
}

@test "rbc_resolve: the explicit advanced signal repeats the batch" {
  # The real repeat contract: the verified-later-conflict path sets the
  # signal alongside its internal rc 2, and the loop re-runs THIS side at
  # the new stop (call 2 completes -> rc 0, exactly two calls).
  _RBC_STUB_CALLS=0
  _rbc_resolve_once() {
    _RBC_STUB_CALLS=$((_RBC_STUB_CALLS + 1))
    if ((_RBC_STUB_CALLS == 1)); then
      _RBC_RESOLVE_ADVANCED=true
      return 2
    fi
    return 0
  }
  local rc=0
  rbc_resolve current true false || rc=$?
  [[ "$rc" -eq 0 ]]
  [[ "$_RBC_STUB_CALLS" -eq 2 ]]
}

@test "_rbc_resolve_once: a batch refuses a stop whose rebase identity changed underneath it" {
  # Between --all iterations the loop re-reads whatever stop is present
  # while KEEPING its confirmation. Each iteration must therefore verify
  # the paused rebase is still the same operation the batch started on
  # (orig-head/onto): a different rebase active in the same worktree is
  # refused, never resolved with the carried authorization.
  local linked snap tmp_dir err
  linked=$(_side_state_linked_checkout)
  _pause_side_state_rebase "$linked"
  snap="$BATS_TEST_TMPDIR/batch-identity-unmerged"
  tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/batch-identity.XXXXXXXX")
  err="$BATS_TEST_TMPDIR/batch-identity.err"

  (
    cd -- "$linked/nested" || exit 9
    # Simulate the mid-batch state with an identity that does NOT match the
    # paused rebase (e.g. the user aborted and started a different rebase
    # between iterations).
    _RBC_BATCH_IDENTITY="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef|cafebabecafebabecafebabecafebabecafebabe"
    declare -A stop=()
    rebase_read_stop "$snap" stop
    [[ "${stop[orig_head]:-}|${stop[onto]:-}" != "$_RBC_BATCH_IDENTITY" ]] || exit 30
    local rc=0
    { _rbc_resolve_once current false false "$tmp_dir"; } 2> "$err" || rc=$?
    [[ "$rc" -eq 1 ]] || exit 20
    grep -q "no longer the operation this batch started on" "$err" || exit 21
  )
  local sub_status=$?
  rm -rf "$tmp_dir"
  [[ "$sub_status" -eq 0 ]]
}

@test "_rbc_resolve_once: the matching batch identity resolves the stop normally" {
  # Control for the identity carry guard: a MID-BATCH identity that DOES
  # match the paused rebase resolves the stop (the refusal is
  # identity-specific, not a generic breakage).
  local linked snap tmp_dir err
  linked=$(_side_state_linked_checkout)
  _pause_side_state_rebase "$linked"
  snap="$BATS_TEST_TMPDIR/batch-identity-ctl-unmerged"
  tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/batch-identity-ctl.XXXXXXXX")
  err="$BATS_TEST_TMPDIR/batch-identity-ctl.err"

  (
    cd -- "$linked/nested" || exit 9
    declare -A stop=()
    rebase_read_stop "$snap" stop
    _RBC_BATCH_IDENTITY="${stop[orig_head]:-}|${stop[onto]:-}"
    HUG_FORCE=true
    export HUG_FORCE
    # The resolving continuation invokes the commit editor; on CI (TERM=dumb,
    # EDITOR unset) git aborts with "Terminal is dumb" before the resolver
    # can complete. Pin a non-interactive editor like the picker suites do.
    GIT_EDITOR=true
    export GIT_EDITOR
    local rc=0
    { _rbc_resolve_once current false false "$tmp_dir"; } 2> "$err" || rc=$?
    # The fixture's branch carries ONE commit: resolving completes the
    # rebase (rc 0) — and never prints the identity refusal. Surface the
    # captured stderr on failure so CI logs show git's own diagnostic.
    if [[ "$rc" -ne 0 ]]; then
      cat "$err" >&2
      exit 40
    fi
    grep -q "Rebase complete" "$err" || exit 41
    grep -q "no longer the operation this batch started on" "$err" && exit 42
    exit 0
  )
  local ctl_status=$?
  rm -rf "$tmp_dir"
  [[ "$ctl_status" -eq 0 ]]
}

@test "rbc_preflight_side: a failed base-commit lookup is an operational error (never an empty base)" {
  # rev-list just proved the replayed commit HAS a parent; if the base
  # lookup (`rev-parse <oid>^`) then FAILS, the preflight must stop with
  # the operational diagnostic. Falling through to an EMPTY base silently
  # compares stage 1 against "no entry" and misreports the stop as a
  # stage-mismatch for manual resolution.
  local root real real_exec shim_dir snap tmp_dir err
  root=$(mktemp -d "${TMPDIR:-/tmp}/rbc-base-fail.XXXXXXXX")
  _stop_fixture_repo "$root" sideA
  # Fixture-local git shim (GIT_EXEC_PATH — the interception the repo's
  # other shim tests prove reaches every git call): refuse EXACTLY the
  # base-commit lookup (`rev-parse --verify --quiet <oid>^`), never the
  # ^{commit} verifications or any other rev-parse form.
  real="$(type -P git)"
  real_exec="$(git --exec-path)"
  shim_dir="$BATS_TEST_TMPDIR/base-fail-git-shim"
  rm -rf "$shim_dir" && mkdir -p "$shim_dir"
  ln -s "$real_exec"/* "$shim_dir"/ 2> /dev/null
  rm -f "$shim_dir/git"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'real=%q\n' "$real"
    printf 'if [[ "$1" == rev-parse && "$2" == --verify && "$4" == *^ && "$4" != *"^{commit}" ]]; then\n'
    printf '  echo "shim: refusing base lookup" >&2\n'
    printf '  exit 1\n'
    printf 'fi\n'
    printf 'exec "$real" "$@"\n'
  } > "$shim_dir/git"
  chmod +x "$shim_dir/git"

  snap="$BATS_TEST_TMPDIR/base-fail-unmerged"
  tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/rbc-base-fail-tmp.XXXXXXXX")
  err="$BATS_TEST_TMPDIR/base-fail.err"
  (
    cd -- "$root/nested" || exit 9
    declare -A stop=()
    rebase_read_stop "$snap" stop || exit 10
    [[ ${stop[kind]} == replay && ${stop[verified_step]} == true ]] || exit 11
    declare -a out_paths=() out_modes=() out_oids=() out_blocked=()
    local out_root="" rc=0
    # PATH shim (probed: this host's git runs builtins in-process, so
    # GIT_EXEC_PATH alone never reaches a directly-called function — the
    # shim must sit FIRST on PATH where bash resolves `git`).
    { PATH="$shim_dir:$PATH" rbc_preflight_side current "$snap" 40 stop "$tmp_dir" \
      out_paths out_modes out_oids out_blocked out_root; } 2> "$err" || rc=$?
    [[ "$rc" -eq 1 ]] || exit 20
    grep -q "Cannot read the replayed commit's base commit" "$err" || exit 21
    grep -q "stage 1 does not match the replayed commit's base" "$err" && exit 22
    exit 0
  )
  local sub_status=$?
  rm -rf "$tmp_dir" "$root"
  [[ "$sub_status" -eq 0 ]]
}

@test "rbc_preflight_side: forwards caller-supplied array names through every helper" {
  # The preflight takes the caller's OUTPUT names as arguments — a library
  # caller may name them anything. The helper calls inside used to pass
  # LITERAL 'paths modes oids blocked root' names, so outputs landed in
  # dynamically-scoped globals and the caller got EMPTY arrays. Every
  # helper call must forward the caller-supplied names.
  local linked snap tmp_dir
  linked=$(_side_state_linked_checkout)
  _pause_side_state_rebase "$linked"
  snap="$BATS_TEST_TMPDIR/preflight-unmerged"
  tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/preflight-names.XXXXXXXX")

  (
    cd -- "$linked/nested" || exit 9
    declare -A stop=()
    declare -a out_paths=() out_modes=() out_oids=() out_blocked=()
    local out_root=""
    rebase_read_stop "$snap" stop || exit 20
    [[ ${stop[kind]} == replay && ${stop[verified_step]} == true ]] || exit 21
    rbc_preflight_side current "$snap" 40 stop "$tmp_dir" \
      out_paths out_modes out_oids out_blocked out_root || exit 23
    [[ ${#out_paths[@]} -eq 1 ]] || exit 30
    [[ ${out_paths[0]} == first.txt ]] || exit 31
    [[ ${out_modes[0]} == 100644 && -n "${out_oids[0]:-}" ]] || exit 32
    [[ ${#out_blocked[@]} -eq 0 ]] || exit 33
    [[ -n "$out_root" ]] || exit 34
    [[ "$out_root" == "$(git rev-parse --show-toplevel)" ]] || exit 35
  )
  local sub_status=$?
  rm -rf "$tmp_dir"
  [[ "$sub_status" -eq 0 ]]
}
