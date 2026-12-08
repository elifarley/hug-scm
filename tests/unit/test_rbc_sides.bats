#!/usr/bin/env bats
# Unit tests for the rbc side-picker resolver (elifarley/hug-scm#362, Task 2).
#
# The fixtures pause a REAL merge-backend rebase in a linked worktree (created
# with `hug wtc topic -y`) and assert index bytes, worktree contents, and
# sequencer state — not just exit codes. `hug rbc-current` (stage 3,
# --theirs) and `hug rbc-other` (stage 2, --ours) must resolve the stop
# paused in the INVOKING worktree, even when called from a subdirectory whose
# path is outside the conflicted files.

load '../test_helper'

setup() {
  require_hug
  export HUG_HOME="$BATS_TEST_DIRNAME/../.."
  TEST_REPO=$(create_test_repo)
  export GIT_EDITOR=true
  # Authorization must come from THIS test run only: an inherited
  # HUG_FORCE/HUG_YES would silently bypass the confirmation fixtures.
  unset HUG_FORCE HUG_YES
  # Gum stays off except in the explicit confirmation tests.
  disable_gum_for_test
  cd "$TEST_REPO" || {
    echo "setup: cannot cd into $TEST_REPO" >&2
    return 1
  }
  # Global-config insurance (create_test_repo already pins hooksPath and
  # excludesFile): rerere must never pre-empt the resolver's conflict
  # handling, and no signing must leak into the recovery rows' fixtures.
  git config rerere.enabled false
  git config commit.gpgSign false
}

teardown() {
  teardown_gum_mock
  # Clear the sequential response list: a leaked sequence must not answer a
  # later test's prompt.
  unset HUG_TEST_GUM_RESPONSES
  unset HUG_TEST_GUM_INPUT
  cleanup_test_repo
}

# -----------------------------------------------------------------------------
# Fixture: two conflict stops in a linked worktree
# -----------------------------------------------------------------------------

# Build the shared history and pause a merge-backend rebase in the linked
# worktree for `topic`, invoked from its nested/ subdirectory. The rebase
# pauses on the FIRST conflict (first.txt); second.txt conflicts at the next
# step. Sets LINKED (linked worktree path) and COMMON_SHA (base commit).
#
# Each topic commit also adds a separate nonconflicting file so that choosing
# stage 2 (the main side) still leaves a nonempty commit — otherwise the
# empty-pick policy would stop the batch instead of continuing.
_fixture_linked_paused() {
  printf 'base-first\n' > first.txt
  printf 'base-second\n' > second.txt
  printf 'unrelated\n' > unrelated.txt
  mkdir -p nested
  printf 'anchor\n' > nested/anchor
  git add first.txt second.txt unrelated.txt nested/anchor
  git commit -q -m 'common'
  COMMON_SHA=$(git rev-parse HEAD)

  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  printf 'topic-note-1\n' > topic-first-note.txt
  git add first.txt topic-first-note.txt
  git commit -q -m 'topic: first side'
  printf 'topic-second\n' > second.txt
  printf 'topic-note-2\n' > topic-second-note.txt
  git add second.txt topic-second-note.txt
  git commit -q -m 'topic: second side'

  git checkout -q main
  printf 'main-first\n' > first.txt
  printf 'main-second\n' > second.txt
  git add first.txt second.txt
  git commit -q -m 'main: both conflict files'

  hug wtc topic -y > /dev/null 2>&1
  LINKED=$(hug wtl --path-only topic)
  if [[ -z "$LINKED" || ! -d "$LINKED/nested" ]]; then
    echo "fixture: linked worktree for topic missing (got '$LINKED')" >&2
    return 1
  fi

  run git -C "$LINKED/nested" rebase --merge main
  if [[ "$status" -ne 1 ]]; then
    echo "fixture: expected rebase exit 1, got $status: $output" >&2
    return 1
  fi
  if [[ "$output" != *"CONFLICT"* ]]; then
    echo "fixture: rebase did not report a conflict" >&2
    return 1
  fi
  local unmerged
  unmerged=$(git -C "$LINKED" diff --name-only --diff-filter=U)
  if [[ "$unmerged" != "first.txt" ]]; then
    echo "fixture: expected first.txt as the genuine first conflict, got: $unmerged" >&2
    return 1
  fi
}

# -----------------------------------------------------------------------------
# Plan step 1 helpers (verbatim contract): plain and batch side selection
# -----------------------------------------------------------------------------

assert_plain_first_pick() {
  local command="$1" expected="$2"
  run hug -C "$LINKED/nested" "$command" -f
  assert_failure 1
  assert_output --partial "paused at the next conflict"
  run git -C "$LINKED" show HEAD:first.txt
  assert_success
  assert_output "$expected"
  run git -C "$LINKED" diff --name-only --diff-filter=U
  assert_success
  assert_output second.txt
}

assert_batch_pick() {
  local command="$1" first="$2" second="$3" state_dir
  run hug -C "$LINKED/nested" "$command" --all -f
  assert_success
  assert_output --partial "Rebase complete"
  [[ "$(cat "$LINKED/first.txt")" == "$first" ]]
  [[ "$(cat "$LINKED/second.txt")" == "$second" ]]
  state_dir=$(git -C "$LINKED" rev-parse --git-path rebase-merge)
  [[ ! -d "$state_dir" ]]
  [[ "$(git -C "$LINKED" symbolic-ref --short HEAD)" == topic ]]
  # The separate nonconflicting files must survive both stops.
  assert_file_exists "$LINKED/topic-first-note.txt"
  assert_file_exists "$LINKED/topic-second-note.txt"
}

# -----------------------------------------------------------------------------
# Plan step 2 helper: full conflict-state snapshot (HEAD, paused ref, index
# bytes, raw conflict file, sequencer step + todo) — works for a paused rebase
# (REBASE_HEAD) and for the sibling merge (MERGE_HEAD).
# -----------------------------------------------------------------------------

snapshot_conflict() {
  local root="$1" name="$2" paused_ref="$3" index_path rebase_dir
  index_path=$(git -C "$root" rev-parse --git-path index) || return
  git -C "$root" rev-parse HEAD "$paused_ref" || return
  git -C "$root" hash-object --no-filters -- "$index_path" "$name" || return
  if [[ $paused_ref == REBASE_HEAD ]]; then
    rebase_dir=$(git -C "$root" rev-parse --git-path rebase-merge) || return
    git -C "$root" hash-object --no-filters -- \
      "$rebase_dir/msgnum" "$rebase_dir/done" "$rebase_dir/git-rebase-todo"
  fi
}

# -----------------------------------------------------------------------------
# Step 1: linked-worktree side selection
# -----------------------------------------------------------------------------

@test "rbc-current: plain pick lands stage 3 and pauses at the next conflict" {
  _fixture_linked_paused
  assert_plain_first_pick rbc-current "topic-first"
}

@test "rbc-other: plain pick lands stage 2 and pauses at the next conflict" {
  _fixture_linked_paused
  assert_plain_first_pick rbc-other "main-first"
}

@test "rbc-current: --all resolves both stops with the topic side" {
  _fixture_linked_paused
  assert_batch_pick rbc-current "topic-first" "topic-second"
}

@test "rbc-other: --all resolves both stops with the main side" {
  _fixture_linked_paused
  assert_batch_pick rbc-other "main-first" "main-second"
}

@test "rbc-current: --all -fq reaches the resolver and suppresses Hug progress" {
  _fixture_linked_paused
  run hug -C "$LINKED/nested" rbc-current --all -fq
  assert_success
  # Same final tree as the verbose batch pick: side contents, note files,
  # branch, and no rebase state.
  [[ "$(cat "$LINKED/first.txt")" == "topic-first" ]]
  [[ "$(cat "$LINKED/second.txt")" == "topic-second" ]]
  assert_file_exists "$LINKED/topic-first-note.txt"
  assert_file_exists "$LINKED/topic-second-note.txt"
  [[ "$(git -C "$LINKED" symbolic-ref --short HEAD)" == topic ]]
  local state_dir
  state_dir=$(git -C "$LINKED" rev-parse --git-path rebase-merge)
  [[ ! -d "$state_dir" ]]
  # Ordinary Hug progress is suppressed: no side banner, no confirmation
  # details, no per-stop resolution chatter. (Git's own continuation output
  # keeps its normal behavior.)
  refute_output --partial "Side:"
  refute_output --partial "Taking a side"
  refute_output --partial "Resolving"
}

@test "primary checkout: stage 2 keeps an earlier cleanly replayed hunk" {
  # A clean first replay edits the first line of first.txt; a later replay
  # conflicts with main on the third line of the SAME file. The stage 2
  # choice must carry the earlier replayed hunk plus main's change.
  printf 'alpha\nbravo\ncharlie\ndelta\necho\n' > first.txt
  printf 'unrelated\n' > unrelated.txt
  mkdir -p nested
  printf 'anchor\n' > nested/anchor
  git add first.txt unrelated.txt nested/anchor
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'alpha-topic\nbravo\ncharlie\ndelta\necho\n' > first.txt
  git commit -q -am 'topic: first hunk'
  printf 'alpha-topic\nbravo\ncharlie-topic\ndelta\necho\n' > first.txt
  printf 'note\n' > topic2-note.txt
  git add first.txt topic2-note.txt
  git commit -q -m 'topic: second hunk'
  git checkout -q main
  printf 'alpha\nbravo\ncharlie-main\ndelta\necho\n' > first.txt
  git commit -q -am 'main: same third line'

  # Replay topic's commits onto main IN THE PRIMARY CHECKOUT: the first
  # replay (the alpha line) lands cleanly, the second (the charlie line)
  # conflicts with main's change to the same file.
  git checkout -q topic
  run git -C "$TEST_REPO" rebase --merge main
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"CONFLICT"* ]]
  # The first replay landed cleanly: stage 2 (the rebased history so far)
  # already contains it, and main's conflicting line is there too.
  local stage2
  stage2=$(git -C "$TEST_REPO" show :2:first.txt)
  [[ "$stage2" == *"alpha-topic"* ]]
  [[ "$stage2" == *"charlie-main"* ]]
  [[ "$stage2" != *"charlie-topic"* ]]

  run hug rbc-other -f
  assert_success
  local final
  final=$(git -C "$TEST_REPO" show HEAD:first.txt)
  [[ "$final" == *"alpha-topic"* ]]
  [[ "$final" == *"charlie-main"* ]]
  [[ "$final" != *"charlie-topic"* ]]
  assert_file_exists "$TEST_REPO/topic2-note.txt"
  [[ -z "$(git -C "$TEST_REPO" diff --name-only --diff-filter=U)" ]]
  [[ "$(git -C "$TEST_REPO" symbolic-ref --short HEAD)" == topic ]]
}

# -----------------------------------------------------------------------------
# Step 2: preview, authorization, and worktree isolation
# -----------------------------------------------------------------------------

@test "dry-run preview shows the side and file without changes (plain, quiet)" {
  _fixture_linked_paused
  local before after
  before=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  run hug -C "$LINKED/nested" rbc-current --dry-run --quiet
  assert_success
  assert_output --partial "first.txt"
  assert_output --partial "current"
  after=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  [[ "$before" == "$after" ]]
}

@test "dry-run preview announces the repeated --all choice (batch, quiet)" {
  _fixture_linked_paused
  local before after
  before=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  run hug -C "$LINKED/nested" rbc-other --all --dry-run -q
  assert_success
  assert_output --partial "first.txt"
  assert_output --partial "other"
  assert_output --partial "repeat"
  after=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  [[ "$before" == "$after" ]]
}

@test "-y alone refuses with exit 3 and requires --force" {
  _fixture_linked_paused
  local before after
  before=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  run hug -C "$LINKED/nested" rbc-current -y --quiet
  assert_failure 3
  assert_output --partial "requires --force"
  after=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  [[ "$before" == "$after" ]]
}

@test "a declined confirmation leaves the stop untouched" {
  _fixture_linked_paused
  enable_gum_simulation
  setup_gum_mock
  export HUG_TEST_GUM_INPUT=cancel
  local before after
  before=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  run hug -C "$LINKED/nested" rbc-current
  teardown_gum_mock
  assert_failure 1
  assert_output --partial "Cancelled"
  after=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  [[ "$before" == "$after" ]]
}

@test "one typed confirmation completes the whole batch" {
  _fixture_linked_paused
  enable_gum_simulation
  setup_gum_mock
  # First prompt answers "resolve"; a SECOND prompt would get "cancel" and
  # fail the batch, so this assertion pins confirm-once-per-invocation.
  export HUG_TEST_GUM_RESPONSES='resolve|cancel'
  run hug -C "$LINKED/nested" rbc-current --all
  teardown_gum_mock
  unset HUG_TEST_GUM_RESPONSES
  assert_success
  assert_output --partial "Rebase complete"
  [[ "$(cat "$LINKED/first.txt")" == "topic-first" ]]
  [[ "$(cat "$LINKED/second.txt")" == "topic-second" ]]
}

@test "side-pickers refuse at a sibling merge and leave both worktrees untouched" {
  _fixture_linked_paused
  # Branch merge-side at the common base, change first.txt there, and merge
  # it into the divergent main while topic stays paused in its worktree.
  git checkout -q -b merge-side "$COMMON_SHA"
  printf 'merge-side-first\n' > first.txt
  git commit -q -am 'merge-side: first.txt'
  git checkout -q main
  run git -C "$TEST_REPO" merge --no-edit merge-side
  [[ "$status" -ne 0 ]]
  [[ -e "$(git -C "$TEST_REPO" rev-parse --git-path MERGE_HEAD)" ]]

  local linked_before linked_after main_before main_after
  linked_before=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  main_before=$(snapshot_conflict "$TEST_REPO" first.txt MERGE_HEAD)

  run hug -C "$TEST_REPO" rbc-current -f
  assert_failure
  run hug -C "$TEST_REPO" rbc-other -f
  assert_failure

  linked_after=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  main_after=$(snapshot_conflict "$TEST_REPO" first.txt MERGE_HEAD)
  [[ "$linked_before" == "$linked_after" ]]
  [[ "$main_before" == "$main_after" ]]
}

# #############################################################################
# # Plan step 10: "Pin alternate stops and failure paths" — every row below
# # builds its own fixture repository (fresh TEST_REPO per BATS test).
# #############################################################################

# -----------------------------------------------------------------------------
# Matrix fixture helpers
# -----------------------------------------------------------------------------

# Standard two-conflict history in the CURRENT repository; leaves HEAD on
# topic (first.txt/second.txt conflict at their respective stops; each topic
# commit carries a separate nonconflicting file so stage 2 stays nonempty).
_fixture_std_history() {
  printf 'base-first\n' > first.txt
  printf 'base-second\n' > second.txt
  printf 'unrelated\n' > unrelated.txt
  mkdir -p nested && printf 'anchor\n' > nested/anchor
  git add first.txt second.txt unrelated.txt nested/anchor
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  printf 'topic-note-1\n' > topic-first-note.txt
  git add first.txt topic-first-note.txt
  git commit -q -m 'topic: first side'
  printf 'topic-second\n' > second.txt
  printf 'topic-note-2\n' > topic-second-note.txt
  git add second.txt topic-second-note.txt
  git commit -q -m 'topic: second side'
  git checkout -q main
  printf 'main-first\n' > first.txt
  printf 'main-second\n' > second.txt
  git add first.txt second.txt
  git commit -q -m 'main: both conflict files'
  git checkout -q topic
}

# Pause a merge-backend rebase of topic onto main on first.txt; fails the
# caller unless Git stopped with a real conflict (exit 1 + CONFLICT output).
_pause_on_first() { # $@ = extra rebase arguments (e.g. --apply, -i, --empty=ask)
  run git rebase --merge "$@" main
  if [[ "$status" -ne 1 ]]; then
    echo "fixture: rebase did not pause on a conflict (exit $status): $output" >&2
    return 1
  fi
  if [[ "$output" != *"CONFLICT"* ]]; then
    echo "fixture: no conflict reported" >&2
    return 1
  fi
}

# Write the chosen stage's blob into the worktree and publish it at stage 0
# (fixture-side manual resolution, mirroring the resolver's own mechanics so
# clean filters and re-adds never rewrite the bytes).
_publish_stage() { # $1=path $2=stage
  local path="$1" stage="$2" oid mode
  oid=$(git rev-parse ":$stage:$path")
  # The stage token is followed by a TAB before the path, so the field split
  # must treat both spaces and tabs as delimiters.
  mode=$(git ls-files -u -s -- "$path" | while IFS=$' \t' read -r m o s rest; do
    if [[ "$s" == "$stage" ]]; then printf '%s\n' "$m"; break; fi
  done)
  git cat-file blob "$oid" > "$path"
  { printf '0 %0*d\t%s\0' 40 0 "$path"
    printf '%s %s 0\t%s\0' "$mode" "$oid" "$path"; } > "$BATS_TEST_TMPDIR/matrix-packet"
  git update-index -z --index-info < "$BATS_TEST_TMPDIR/matrix-packet"
}

# Byte image of the raw unmerged index, for preservation assertions.
_unmerged_hash() {
  git ls-files -u -z | git hash-object --stdin
}

# Install a fixture-local hook (script body on stdin) in the CURRENT repo.
_install_hook() { # $1 = hook name (post-checkout, ...)
  local hooks_dir
  hooks_dir="$(git rev-parse --absolute-git-dir)/hooks"
  mkdir -p "$hooks_dir"
  cat > "$hooks_dir/$1"
  chmod +x "$hooks_dir/$1"
}

# Build a fixture-local git shim that refuses (or sabotages) exactly one
# subcommand and delegates everything else. Prints the shim directory; the
# test exports it as GIT_EXEC_PATH for the hug invocation.
#
# WHY GIT_EXEC_PATH and not PATH: git prepends its exec-path to the PATH a
# subcommand child sees, and on Debian/Ubuntu that exec-path carries a full
# `git` binary (/usr/lib/git-core/git) — so a plain PATH shim never
# intercepts the resolver's calls. A mirrored exec-path with our shim `git`
# in front is the interception point that reaches every call.
_setup_git_shim() { # $1 = subcommand to target (checkout | update-index)
  local shim_dir="$BATS_TEST_TMPDIR/git-shim"
  local real real_exec
  real="$(type -P git)"
  real_exec="$(git --exec-path)"
  rm -rf "$shim_dir" && mkdir -p "$shim_dir"
  # Mirror the real exec-path so git's own dispatch keeps working.
  ln -s "$real_exec"/* "$shim_dir"/ 2> /dev/null
  rm -f "$shim_dir/git" # drop the mirrored git; the shim replaces it
  {
    printf '#!/usr/bin/env bash\n'
    printf 'real=%q\n' "$real"
    printf 'if [[ "$1" == %q ]]; then\n' "$1"
    if [[ "$1" == "update-index" ]]; then
      # Sabotage: create the lock FIRST, then delegate, so Git rejects the
      # write through its own index locking (not an artificial exit code).
      printf '  d=$("$real" rev-parse --absolute-git-dir)\n'
      printf '  : > "$d/index.lock"\n'
      printf 'fi\n'
      printf 'exec "$real" "$@"\n'
    else
      printf '  echo "shim: refusing %s" >&2\n' "$1"
      printf '  exit 1\n'
      printf 'fi\n'
      printf 'exec "$real" "$@"\n'
    fi
  } > "$shim_dir/git"
  chmod +x "$shim_dir/git"
  printf '%s\n' "$shim_dir"
}

# -----------------------------------------------------------------------------
# Row: Exact index and unusual path
#
# The continuation refusal is DETERMINISTIC — do not "fix" it into a
# sleep/second-boundary workaround. `git update-index --index-info` writes
# stage-0 entries with NO valid stat data, so Git is forced to recheck the
# file's content against the index on the next refresh; the clean filter
# diverges from the published blob, the sequencer sees an unstaged change,
# and continuation refuses on git 2.43.0 exactly as the plan expects —
# reporting it as a (misleading) unresolved-conflict error with no unmerged
# stages. Sleeping across the second boundary still refuses. The refusal is
# pinned via rebase state + exit status.
# -----------------------------------------------------------------------------

@test "matrix/exact-index: tab/newline path keeps executable stage-3 bytes through a clean filter" {
  local fn=$'file [x],\tname\nnext.txt'
  printf 'base: payload\n' > "$fn"
  printf 'unrelated\n' > unrelated.txt
  git add "$fn" unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic: payload\n' > "$fn"
  chmod +x "$fn"
  git add "$fn"
  git commit -q -m 'topic: payload'
  git checkout -q main
  printf 'main: payload\n' > "$fn"
  git add "$fn"
  git commit -q -m 'main: payload'
  git checkout -q topic

  run git rebase --merge main
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"CONFLICT"* ]]

  # Clean filter + attributes configured AFTER the rebase pauses.
  git config filter.rbc.clean "sed 's/^topic:/normalized:/'"
  printf 'file* filter=rbc\n' > "$(git rev-parse --absolute-git-dir)/info/attributes"
  # An unrelated staged entry must survive untouched.
  printf 'staged-unrelated\n' > staged-note.txt
  git add staged-note.txt
  local oid3 note_before
  oid3=$(git rev-parse ":3:$fn")
  # ls-files takes PATHSPECS (the [x] in the name would glob), so pin
  # literal semantics; rev-parse's :3:<path> syntax is already literal. The
  # path embeds newlines, so record slicing must use fixed-string counts —
  # the mode/oid/stage prefix of the executable stage 3 appears exactly once
  # (stages 1 and 2 carry different blobs).
  [[ "$(GIT_LITERAL_PATHSPECS=1 git ls-files -u -s -z -- "$fn" | tr -d '\0' \
    | grep -cF "100755 $oid3 3"$'\t')" -eq 1 ]]
  note_before=$(GIT_LITERAL_PATHSPECS=1 git ls-files -s staged-note.txt)

  # Continuation REFUSES, deterministically: the stage-0 entry was written
  # by update-index --index-info with no valid stat data, which forces a
  # content recheck — the clean filter diverges from the published blob, the
  # sequencer sees an unstaged change, and git 2.43 reports it as a
  # (misleading) unresolved-conflict error with no unmerged stages — so the
  # refusal is asserted via rebase state and exit status, exactly as the
  # plan prescribes.
  local step_before stopped_before
  step_before=$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")
  stopped_before=$(cat "$(git rev-parse --git-path rebase-merge)/stopped-sha")

  run hug rbc-current -f
  assert_failure
  assert_output --partial "You must edit all merge conflicts"

  # Stage 0 preserves the chosen mode and OID; the unrelated entry survives;
  # HEAD and the sequencer stay at the same stop.
  [[ "$(GIT_LITERAL_PATHSPECS=1 git ls-files -s -z -- "$fn" | tr -d '\0' \
    | grep -cF "100755 $oid3 0"$'\t')" -eq 1 ]]
  [[ "$(GIT_LITERAL_PATHSPECS=1 git ls-files -s staged-note.txt)" == "$note_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/stopped-sha")" == "$stopped_before" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Invocation directory and pathspec
# -----------------------------------------------------------------------------

# Independent paused repo with a literal-metacharacter root conflict
# ([a].txt) and a tracked lookalike (a.txt); stage 3 carries $2.
_two_paused_repo() { # $1=root $2=stage-3 payload
  local root="$1" payload="$2"
  git init -q --initial-branch=main "$root"
  git -C "$root" config user.email "test@hug-scm.test"
  git -C "$root" config user.name "Hug Test"
  printf 'base\n' > "$root/[a].txt"
  printf 'lookalike\n' > "$root/a.txt"
  mkdir -p "$root/nested"
  printf 'anchor\n' > "$root/nested/anchor"
  git -C "$root" add .
  git -C "$root" commit -q -m 'common'
  git -C "$root" checkout -q -b topic
  printf '%s\n' "$payload" > "$root/[a].txt"
  git -C "$root" add -A
  git -C "$root" commit -q -m 'topic: bracket side'
  git -C "$root" checkout -q main
  printf 'main-bracket\n' > "$root/[a].txt"
  git -C "$root" add -A
  git -C "$root" commit -q -m 'main: bracket side'
  git -C "$root" checkout -q topic
  git -C "$root" rebase --merge main > /dev/null 2>&1 || true
  (
    cd -- "$root" || exit 1
    [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  )
}

@test "matrix/pathspec: literal metacharacter resolves in the newline repo; dirty lookalike is preserved" {
  local parent="$BATS_TEST_TMPDIR/two-paused"
  local weird=$'repo\n\n'
  rm -rf "$parent" && mkdir -p "$parent"
  _two_paused_repo "$parent/repo" sideA
  _two_paused_repo "$parent/$weird" sideB
  ln -s "repo/.git" "$parent/.git"

  local blob_b a_before step_before sibling_before sibling_after
  blob_b=$(git -C "$parent/$weird" rev-parse ':3:[a].txt')
  a_before=$(git -C "$parent/$weird" ls-files -s a.txt)
  # --git-path answers relative to the queried directory, so the read must
  # run from THAT directory (same rule the resolver itself follows).
  step_before=$(cd -- "$parent/$weird" && cat "$(git rev-parse --git-path rebase-merge)/msgnum")
  sibling_before=$(snapshot_conflict "$parent/repo" '[a].txt' REBASE_HEAD)

  # Dirty lookalike appears AFTER the rebase pauses.
  printf 'dirty-lookalike\n' > "$parent/$weird/a.txt"

  GIT_DIR=../.git GIT_WORK_TREE=.. GIT_LITERAL_PATHSPECS=1 \
    run hug -C "$parent/$weird/nested" rbc-current -f
  assert_failure
  refute_output --partial "Rebase complete"

  # The selected stage IS staged (Git merely refused to continue on the
  # dirty lookalike).
  [[ "$(git -C "$parent/$weird" rev-parse ':0:[a].txt')" == "$blob_b" ]]
  # Distractor: raw worktree bytes, index entry, HEAD, and the paused state.
  [[ "$(cat "$parent/$weird/a.txt")" == "dirty-lookalike" ]]
  [[ "$(git -C "$parent/$weird" ls-files -s a.txt)" == "$a_before" ]]
  [[ "$(cd -- "$parent/$weird" && cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
  # The sibling repo (reachable through the .git symlink trap) is untouched.
  sibling_after=$(snapshot_conflict "$parent/repo" '[a].txt' REBASE_HEAD)
  [[ "$sibling_before" == "$sibling_after" ]]
}

@test "matrix/pathspec: diff.relative=true allows continuation from nested with a root-level staged change" {
  _fixture_linked_paused
  git -C "$LINKED" config diff.relative true
  # A root-level staged change made during the pause.
  printf 'staged-at-root\n' > "$LINKED/unrelated.txt"
  git -C "$LINKED" add unrelated.txt

  run hug -C "$LINKED/nested" rbc-current -f
  assert_failure 1 # plain mode: first stop resolved, rebase paused again
  assert_output --partial "paused at the next conflict"
  # The root-level staged change survived the continuation from nested/.
  local staged_oid
  staged_oid=$(printf 'staged-at-root\n' | git -C "$LINKED" hash-object --stdin)
  [[ "$(git -C "$LINKED" rev-parse :0:unrelated.txt)" == "$staged_oid" ]]
}

# -----------------------------------------------------------------------------
# Row: Missing stage
# -----------------------------------------------------------------------------

@test "matrix/missing-stage: modify/delete stop refuses rbc-current and preserves the stop" {
  printf 'base-first\n' > first.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  git rm -q first.txt
  git commit -q -m 'topic: delete first'
  git checkout -q main
  printf 'main-first\n' > first.txt
  git add first.txt
  git commit -q -m 'main: edit first'
  git checkout -q topic

  run git rebase --merge main
  [[ "$status" -eq 1 ]]

  local before head_before
  before=$(snapshot_conflict "$TEST_REPO" first.txt REBASE_HEAD)
  head_before=$(git rev-parse HEAD)

  run hug rbc-current -f
  assert_failure
  assert_output --partial "no stage 3 entry"
  assert_output --partial "first.txt"

  local after
  after=$(snapshot_conflict "$TEST_REPO" first.txt REBASE_HEAD)
  [[ "$before" == "$after" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
}

# -----------------------------------------------------------------------------
# Row: Directory/file collisions
# -----------------------------------------------------------------------------

# One stop conflicting on TWO files (first.txt and third.txt).
_fixture_two_file_stop() {
  printf 'base-first\n' > first.txt
  printf 'base-third\n' > third.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt third.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  printf 'topic-third\n' > third.txt
  git add first.txt third.txt
  git commit -q -m 'topic: two files'
  git checkout -q main
  printf 'main-first\n' > first.txt
  printf 'main-third\n' > third.txt
  git add first.txt third.txt
  git commit -q -m 'main: two files'
  git checkout -q topic
}

@test "matrix/collisions: directory at the conflict path blocks preview and force before any checkout" {
  _fixture_two_file_stop
  run git rebase --merge main
  [[ "$status" -eq 1 ]]
  [[ "$(git diff --name-only --diff-filter=U)" == $'first.txt\nthird.txt' ]]

  # Replace the conflict file with a directory holding an untracked edit.
  rm first.txt
  mkdir first.txt
  printf 'untracked-edit\n' > first.txt/edit

  local stages_before unmerged_before head_before
  stages_before=$(_unmerged_hash)
  unmerged_before=$(git diff --name-only --diff-filter=U)
  head_before=$(git rev-parse HEAD)

  # Preview identifies the collision.
  run hug rbc-current --dry-run
  assert_failure
  assert_output --partial "a directory occupies the conflict path"
  assert_output --partial "first.txt"

  # Force refuses too, and NOTHING was checked out: third.txt (the ordinary
  # conflict in the same stop) is still unmerged, proving preflight precedes
  # all checkout.
  run hug rbc-current -f
  assert_failure
  assert_output --partial "a directory occupies the conflict path"
  [[ "$(git diff --name-only --diff-filter=U)" == "$unmerged_before" ]]
  [[ "$(_unmerged_hash)" == "$stages_before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(cat first.txt/edit)" == "untracked-edit" ]]
}

@test "matrix/collisions: indexed ancestor (stage 0 at name above conflicted name/child) blocks resolution" {
  printf 'base-child\n' > first.txt
  mkdir -p name
  printf 'base-child\n' > name/child
  git add first.txt name
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-child\n' > name/child
  git add name/child
  git commit -q -m 'topic: child'
  git checkout -q main
  printf 'main-child\n' > name/child
  git add name/child
  git commit -q -m 'main: child'
  git checkout -q topic

  run git rebase --merge main
  [[ "$status" -eq 1 ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "name/child" ]]

  # Index-only collision: a stage 0 entry at the ANCESTOR path (no file on
  # disk), injected through the real sequencer state's index.
  local blob
  blob=$(printf 'obstacle-ancestor\n' | git hash-object --stdin)
  { printf '0 %0*d\t%s\0' 40 0 name
    printf '100644 %s 0\t%s\0' "$blob" name; } > "$BATS_TEST_TMPDIR/matrix-packet"
  git update-index -z --index-info < "$BATS_TEST_TMPDIR/matrix-packet"

  local stages_before head_before
  stages_before=$(_unmerged_hash)
  head_before=$(git rev-parse HEAD)

  run hug rbc-current -f
  assert_failure
  assert_output --partial "name/child"
  assert_output --partial "across a directory/file boundary"

  # The two entries coexist; the obstructing index path has NO file on disk
  # (the parent directory of the conflict file is, of course, a directory);
  # every stage record and the sequencer stay intact. (A plain "name"
  # pathspec also matches the descendant name/child records, hence head -1
  # over the index-sorted output.)
  [[ "$(git ls-files -s -- name | head -1)" == "100644 $blob 0"$'\t'"name" ]]
  [[ ! -f name ]]
  [[ -n "$(git ls-files -u -s -- name/child)" ]]
  [[ "$(_unmerged_hash)" == "$stages_before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
}

@test "matrix/collisions: indexed descendant (stage 0 at name/child below conflicted name) blocks resolution" {
  printf 'base-name\n' > name
  printf 'unrelated\n' > unrelated.txt
  git add name unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-name\n' > name
  git add name
  git commit -q -m 'topic: name'
  git checkout -q main
  printf 'main-name\n' > name
  git add name
  git commit -q -m 'main: name'
  git checkout -q topic

  run git rebase --merge main
  [[ "$status" -eq 1 ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "name" ]]

  # Index-only collision: a stage 0 entry at the DESCENDANT path (absent on
  # disk — the worktree cannot hold both name and name/child).
  local blob
  blob=$(printf 'obstacle-descendant\n' | git hash-object --stdin)
  { printf '0 %0*d\t%s\0' 40 0 name/child
    printf '100644 %s 0\t%s\0' "$blob" name/child; } > "$BATS_TEST_TMPDIR/matrix-packet"
  git update-index -z --index-info < "$BATS_TEST_TMPDIR/matrix-packet"

  local stages_before head_before
  stages_before=$(_unmerged_hash)
  head_before=$(git rev-parse HEAD)

  run hug rbc-current -f
  assert_failure
  assert_output --partial "name"
  assert_output --partial "across a directory/file boundary"

  [[ "$(git ls-files -s name/child)" == "100644 $blob 0"$'\t'"name/child" ]]
  [[ ! -e name/child ]]
  [[ -n "$(git ls-files -u -s -- name)" ]]
  [[ "$(_unmerged_hash)" == "$stages_before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
}

# -----------------------------------------------------------------------------
# Row: Failing checkout or index update
# -----------------------------------------------------------------------------

@test "matrix/shim: a failing git checkout keeps the unmerged snapshot and never continues" {
  _fixture_std_history
  _pause_on_first
  local shim_dir
  shim_dir=$(_setup_git_shim checkout)

  local before head_before step_before
  before=$(_unmerged_hash)
  head_before=$(git rev-parse HEAD)
  step_before=$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")

  # The shim rides in as GIT_EXEC_PATH (see the helper's note): every git
  # call the resolver makes routes through it, and the checkout is refused.
  GIT_EXEC_PATH="$shim_dir" run hug rbc-current -f
  assert_failure
  assert_output --partial "git checkout failed for"
  assert_output --partial "first.txt"

  # The initial unmerged snapshot and the pending HEAD are untouched, the
  # step is the same, and continuation was never attempted (the sequencer
  # would have moved the step or committed).
  [[ "$(_unmerged_hash)" == "$before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
}

@test "matrix/shim: a failing index publication (real index.lock) never reaches continuation" {
  _fixture_std_history
  _pause_on_first
  local shim_dir
  shim_dir=$(_setup_git_shim update-index)

  local before head_before step_before
  before=$(_unmerged_hash)
  head_before=$(git rev-parse HEAD)
  step_before=$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")

  GIT_EXEC_PATH="$shim_dir" run hug rbc-current -f
  assert_failure
  assert_output --partial "git update-index rejected"

  # The shim's fixture-local index.lock must not outlive the test: Git
  # rejected the write, and Hug stopped before continuation.
  rm -f "$(git rev-parse --absolute-git-dir)/index.lock"
  [[ "$(_unmerged_hash)" == "$before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Index changes before publication
# -----------------------------------------------------------------------------

@test "matrix/hook: a checkout hook staging a manual resolution stops Hug before update-index" {
  _fixture_std_history
  _pause_on_first
  local manual_blob
  manual_blob=$(printf 'hook-manual\n' | git hash-object --stdin)
  _install_hook post-checkout <<HOOK
#!/bin/sh
if [ "\$3" = "0" ]; then
  printf 'hook-manual\n' > first.txt
  git add first.txt
fi
exit 0
HOOK

  local head_before step_before
  head_before=$(git rev-parse HEAD)
  step_before=$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")

  run hug rbc-current -f
  assert_failure
  assert_output --partial "changed before the index write"

  # The hook's manual stage 0 entry remains; the final unmerged snapshot
  # differs from the initial one (first.txt was resolved by the hook).
  [[ "$(git rev-parse :0:first.txt)" == "$manual_blob" ]]
  [[ -z "$(git diff --name-only --diff-filter=U)" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Checkout hook changes the selected path
# -----------------------------------------------------------------------------

@test "matrix/hook: a hook rewriting the selected file fails continuation at the same step" {
  _fixture_std_history
  _pause_on_first
  _install_hook post-checkout <<HOOK
#!/bin/sh
if [ "\$3" = "0" ]; then
  printf 'hook-marker\n' > first.txt
fi
exit 0
HOOK

  local oid3 head_before
  oid3=$(git rev-parse :3:first.txt)
  head_before=$(git rev-parse HEAD)

  run hug rbc-current -f
  assert_failure

  # Native continuation failed at the current step: stage 0 still holds the
  # selected OID and the worktree still holds the hook's edit.
  [[ "$(git rev-parse :0:first.txt)" == "$oid3" ]]
  [[ "$(cat first.txt)" == "hook-marker" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
}

# -----------------------------------------------------------------------------
# Row: Checkout hook advances HEAD
# -----------------------------------------------------------------------------

@test "matrix/hook: a hook moving HEAD stops Hug before publication with the unmerged records intact" {
  _fixture_std_history
  _pause_on_first
  local decoy
  decoy=$(git commit-tree HEAD^{tree} -p HEAD^ -m 'hook decoy')
  _install_hook post-checkout <<HOOK
#!/bin/sh
if [ "\$3" = "0" ]; then
  git update-ref HEAD "\$RBC_DECOY"
fi
exit 0
HOOK

  local unmerged_before step_before stopped_before
  unmerged_before=$(_unmerged_hash)
  step_before=$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")
  stopped_before=$(cat "$(git rev-parse --git-path rebase-merge)/stopped-sha")

  RBC_DECOY="$decoy" run hug rbc-current -f
  assert_failure
  assert_output --partial "changed before the index write"

  # Hug stopped before the index write and continuation: the hook's HEAD
  # change is preserved for inspection and the unmerged records are intact.
  [[ "$(git rev-parse HEAD)" == "$decoy" ]]
  [[ "$(_unmerged_hash)" == "$unmerged_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/stopped-sha")" == "$stopped_before" ]]
}

# -----------------------------------------------------------------------------
# Row: Editor failure
# -----------------------------------------------------------------------------

@test "matrix/editor: GIT_EDITOR=false stops the batch at the first stop with the selection staged" {
  _fixture_std_history
  _pause_on_first
  local oid3 head_before
  oid3=$(git rev-parse :3:first.txt)
  head_before=$(git rev-parse HEAD)

  GIT_EDITOR=false run hug rbc-current --all -f
  assert_failure

  # The first selection is staged; the step and HEAD remain pending; the
  # second stop was not handled (the rebase is still paused at step 1).
  [[ "$(git rev-parse :0:first.txt)" == "$oid3" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "1" ]]
  [[ -z "$(git diff --name-only --diff-filter=U)" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Deliberate pause
#
# The sequence editor inserts a `b` (abbreviated spelling) after the first
# pick, with rebase.abbreviateCommands enabled — however Git renders the
# token in `done`, the reader normalizes it and both modes must recognize a
# deliberate break pause. Plain mode preserves Git's ZERO exit status (a
# deliberate pause is a normal stop for Git); batch mode returns 1.
# -----------------------------------------------------------------------------

# History whose FIRST pick conflicts (first.txt) and whose second pick is
# clean (third.txt), leaving HEAD on topic with the todo awaiting a sequence
# editor.
_fixture_break_pause() {
  printf 'base-first\n' > first.txt
  printf 'base-third\n' > third.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt third.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  printf 'topic-note\n' > topic-note.txt
  git add first.txt topic-note.txt
  git commit -q -m 'topic: conflict pick'
  printf 'clean-third\n' > third.txt
  git add third.txt
  git commit -q -m 'topic: clean pick'
  git checkout -q main
  printf 'main-first\n' > first.txt
  git add first.txt
  git commit -q -m 'main: conflict side'
  git checkout -q topic
  git config rebase.abbreviateCommands true
}

@test "matrix/break: plain mode reports the deliberate pause and preserves Git's zero exit status" {
  _fixture_break_pause
  GIT_SEQUENCE_EDITOR="sed -i '2i b'" _pause_on_first -i
  # Native Git reached the CONFLICT first; resolving it lets Git run into
  # the deliberate break during continuation.
  local oid3
  oid3=$(git rev-parse :3:first.txt)
  run hug rbc-current -f
  assert_success
  assert_output --partial "paused deliberately"
  assert_output --partial "break"
  # Git's zero exit status is preserved (no fabricated failure), and the
  # remaining todo still holds the clean pick.
  local todo
  todo=$(cat "$(git rev-parse --git-path rebase-merge)/git-rebase-todo")
  [[ "$todo" == *'pick'*'clean pick'* ]]
  [[ "$(git rev-parse :0:first.txt)" == "$oid3" ]]
  # The clean pick has NOT been applied yet (it sits behind the break).
  [[ "$(cat third.txt)" == 'base-third' ]]
}

@test "matrix/break: batch mode returns 1 as incomplete and preserves the remaining todo" {
  _fixture_break_pause
  GIT_SEQUENCE_EDITOR="sed -i '2i b'" _pause_on_first -i
  run hug rbc-current --all -f
  assert_failure 1
  assert_output --partial "paused deliberately"
  assert_output --partial "incomplete"
  refute_output --partial "Rebase complete"
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/git-rebase-todo")" == *'clean pick'* ]]
}

# -----------------------------------------------------------------------------
# Row: A later resolution staged by rerere
#
# Both conflict files share identical base/receiving/incoming contents so
# their conflict preimages match; the resolution learned at stop 1 is
# auto-staged by rerere at stop 2, and each mode must stop with
# review-and-continue guidance instead of continuing a second time.
# -----------------------------------------------------------------------------

_fixture_rerere() {
  printf 'base\n' > first.txt
  printf 'base\n' > second.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt second.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic\n' > first.txt
  git add first.txt
  git commit -q -m 'topic: first file'
  printf 'topic\n' > second.txt
  git add second.txt
  git commit -q -m 'topic: second file'
  git checkout -q main
  printf 'main\n' > first.txt
  printf 'main\n' > second.txt
  git add first.txt second.txt
  git commit -q -m 'main: both files'
  git checkout -q topic
  git config rerere.enabled true
  git config rerere.autoupdate true
}

@test "matrix/rerere: plain mode leaves the auto-staged resolution with review guidance" {
  _fixture_rerere
  _pause_on_first
  local resolved_blob
  resolved_blob=$(printf 'topic\n' | git hash-object --stdin)
  run hug rbc-current -f
  assert_failure
  assert_output --partial "resolution is already staged"
  assert_output --partial "git diff --cached"
  # Git advanced to stop 2, where rerere auto-staged the learned resolution.
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "2" ]]
  [[ "$(git rev-parse :0:second.txt)" == "$resolved_blob" ]]
  [[ -z "$(git diff --name-only --diff-filter=U)" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  refute_output --partial "Rebase complete"
}

@test "matrix/rerere: batch mode stops at the staged resolution without continuing again" {
  _fixture_rerere
  _pause_on_first
  run hug rbc-current --all -f
  assert_failure
  assert_output --partial "resolution is already staged"
  # Only ONE continuation ran: the rebase is paused at stop 2 with rerere's
  # resolution staged, and Hug did not continue a second time.
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "2" ]]
  [[ -z "$(git diff --name-only --diff-filter=U)" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Autostash conflict
# -----------------------------------------------------------------------------

@test "matrix/autostash: post-rebase pop conflict reports recovery without a completion banner" {
  _fixture_std_history
  # An unstaged edit to the SECOND conflict file on topic, before the rebase
  # starts (autostash will carry it and re-apply it after the replay).
  printf 'unstashed-edit\n' >> second.txt
  _pause_on_first --autostash

  run hug rbc-other --all -f
  assert_failure
  assert_output --partial "cannot continue automatically"

  # Git continuation ended the rebase (no state directory) but the autostash
  # pop left second.txt unmerged.
  [[ ! -d "$(git rev-parse --git-path rebase-merge)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "second.txt" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Nested conflict (exec merge with --reschedule-failed-exec)
# -----------------------------------------------------------------------------

@test "matrix/nested: a failed exec merge is preserved with MERGE_HEAD and the nested file" {
  # The first (conflicting) pick also introduces third.txt, so the exec'd
  # merge against merge-side's divergent third.txt add/add-conflicts.
  printf 'base-first\n' > first.txt
  printf 'base-second\n' > second.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt second.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b merge-side
  printf 'side-third\n' > third.txt
  git add third.txt
  git commit -q -m 'merge-side: third'
  git checkout -q main
  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  printf 'topic-third\n' > third.txt
  printf 'topic-note\n' > topic-note.txt
  git add first.txt third.txt topic-note.txt
  git commit -q -m 'topic: first side'
  printf 'topic-second\n' > second.txt
  printf 'topic-note-2\n' > topic-second-note.txt
  git add second.txt topic-second-note.txt
  git commit -q -m 'topic: second side'
  git checkout -q main
  printf 'main-first\n' > first.txt
  printf 'main-second\n' > second.txt
  git add first.txt second.txt
  git commit -q -m 'main: both conflict files'
  git checkout -q topic

  GIT_SEQUENCE_EDITOR="sed -i '1a exec git merge --no-edit merge-side'" \
    _pause_on_first -i --reschedule-failed-exec

  run hug rbc-current --all -f
  assert_failure
  # The batch handled the genuine first stop, then stopped at the nested
  # conflict: MERGE_HEAD and the nested unresolved file are preserved.
  [[ -e "$(git rev-parse --git-path MERGE_HEAD)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "third.txt" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" -gt 1 ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Conflicts after an edit pause
#
# A clean first pick marked `edit` stops with the `amend` marker recorded and
# a CLEAN tree. Any conflicting operation stacked on that pause (merge,
# cherry-pick, revert, stash apply, git am) makes BOTH side-pickers refuse
# while preserving the outer rebase, the nested heads, the raw index, and
# the working tree.
# -----------------------------------------------------------------------------

# Pause a rebase at a deliberate `edit` after a clean first pick that changed
# third.txt to 'topic-third'. Captures EDIT_TARGET (the merge-side tip, used
# as the conflicting revert target) and leaves HEAD on topic in TEST_REPO.
_fixture_edit_pause() {
  printf 'base-first\n' > first.txt
  printf 'base-third\n' > third.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt third.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b merge-side
  printf 'side-third\n' > third.txt
  git add third.txt
  git commit -q -m 'merge-side: third'
  EDIT_TARGET=$(git rev-parse HEAD)
  git checkout -q main
  git checkout -q -b topic
  printf 'topic-third\n' > third.txt
  git add third.txt
  git commit -q -m 'topic: third'
  printf 'topic-first\n' > first.txt
  git add first.txt
  git commit -q -m 'topic: first'
  git checkout -q main
  printf 'main-first\n' > first.txt
  git add first.txt
  git commit -q -m 'main: first'
  git checkout -q topic
  # The deliberate `edit` stop is a NORMAL exit for Git (exit 0, no
  # conflict), unlike the conflict stops `_pause_on_first` expects.
  GIT_SEQUENCE_EDITOR="sed -i '1s/^pick/edit/'" run git rebase -i --merge main
  [[ "$status" -eq 0 ]]
  [[ -e "$(git rev-parse --git-path rebase-merge)/amend" ]]
  [[ -z "$(git diff --name-only --diff-filter=U)" ]]
}

# Assert both side-pickers refuse at the stacked conflict and nothing moved.
_assert_edit_pause_refusals() {
  local before head_before amend_before
  before=$(_unmerged_hash)
  head_before=$(git rev-parse HEAD)
  amend_before=$(cat "$(git rev-parse --git-path rebase-merge)/amend")

  run hug rbc-current -f
  assert_failure
  refute_output --partial "Resolving"
  run hug rbc-other -f
  assert_failure
  refute_output --partial "Resolving"

  [[ "$(_unmerged_hash)" == "$before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/amend")" == "$amend_before" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
}

@test "matrix/edit-pause: conflicting merge stacked on the pause is refused" {
  _fixture_edit_pause
  git merge --no-edit merge-side > /dev/null 2>&1 || true
  [[ -e "$(git rev-parse --git-path MERGE_HEAD)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "third.txt" ]]
  _assert_edit_pause_refusals
  [[ -e "$(git rev-parse --git-path MERGE_HEAD)" ]]
}

@test "matrix/edit-pause: conflicting cherry-pick stacked on the pause is refused" {
  _fixture_edit_pause
  # A commit that moves third.txt further (side-third -> cherry-third) so
  # cherry-picking it onto topic-third conflicts.
  git checkout -q merge-side
  printf 'cherry-third\n' > third.txt
  git commit -q -am 'merge-side: cherry'
  local pick
  pick=$(git rev-parse HEAD)
  git checkout -q topic
  git cherry-pick "$pick" > /dev/null 2>&1 || true
  [[ -e "$(git rev-parse --git-path CHERRY_PICK_HEAD)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "third.txt" ]]
  _assert_edit_pause_refusals
  [[ -e "$(git rev-parse --git-path CHERRY_PICK_HEAD)" ]]
}

@test "matrix/edit-pause: conflicting revert after an amended pause is refused" {
  _fixture_edit_pause
  # Amend the stopped commit first (the saved amend OID then differs from
  # HEAD), so reverting the ORIGINAL pick conflicts with the amended tree.
  printf 'amended-third\n' > third.txt
  git commit -q -a --amend --no-edit
  git revert --no-edit "$EDIT_TARGET" > /dev/null 2>&1 || true
  [[ "$(git diff --name-only --diff-filter=U)" == "third.txt" ]]
  _assert_edit_pause_refusals
}

@test "matrix/edit-pause: conflicting stash apply after an amended pause is refused" {
  _fixture_edit_pause
  printf 'stash-third\n' > third.txt
  git stash -q
  printf 'amended-third\n' > third.txt
  git commit -q -a --amend --no-edit
  git stash apply > /dev/null 2>&1 || true
  [[ "$(git diff --name-only --diff-filter=U)" == "third.txt" ]]
  _assert_edit_pause_refusals
}

@test "matrix/edit-pause: git am -3 with both backend directories requires inspection" {
  _fixture_edit_pause
  git format-patch -1 --stdout "$EDIT_TARGET" > "$BATS_TEST_TMPDIR/pause.patch"
  git am -3 "$BATS_TEST_TMPDIR/pause.patch" > /dev/null 2>&1 || true
  # Both backend directories now exist: the failed `git am -3` stacked its
  # rebase-apply state onto the paused merge-backend rebase.
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  [[ -d "$(git rev-parse --git-path rebase-apply)" ]]
  run hug rbc-current -f
  assert_failure
  assert_output --partial "cannot be classified"
  run hug rbc-other -f
  assert_failure
  assert_output --partial "cannot be classified"
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  [[ -d "$(git rev-parse --git-path rebase-apply)" ]]
}

# -----------------------------------------------------------------------------
# Row: Stash conflict after staging a replay
# -----------------------------------------------------------------------------

# Pause an ordinary pick conflict (first.txt) where the replay cleanly
# carries nothing else; main ALSO changed third.txt so a stash application
# on that path can genuinely conflict. Sets STASH_PARENT context.
_fixture_stash_conflict() {
  printf 'base-first\n' > first.txt
  printf 'base-third\n' > third.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt third.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  git add first.txt
  git commit -q -m 'topic: first'
  printf 'stash-third\n' > third.txt
  git stash -q
  git checkout -q main
  printf 'main-first\n' > first.txt
  printf 'main-third\n' > third.txt
  git add first.txt third.txt
  git commit -q -m 'main: first and third'
  git checkout -q topic
  _pause_on_first
}

@test "matrix/stash: stash conflict on another path after staging the replay refuses both pickers" {
  _fixture_stash_conflict
  # Stage the valid replay resolution FIRST, then stack the stash conflict.
  _publish_stage first.txt 3
  git stash apply > /dev/null 2>&1 || true
  [[ "$(git diff --name-only --diff-filter=U)" == "third.txt" ]]

  # The saved stop, paused object, and heads would pass the sequencer checks
  # alone: the staged replay resolution equals the replayed pick's blob.
  [[ "$(git rev-parse :0:first.txt)" == "$(git rev-parse REBASE_HEAD:first.txt)" ]]

  run hug rbc-current -f
  assert_failure
  assert_output --partial "third.txt"
  assert_output --partial "stage 3 does not match the incoming commit"
  run hug rbc-other -f
  assert_failure

  # The staged replay, the stash conflict, and the rebase state survive.
  [[ "$(git rev-parse :0:first.txt)" == "$(git rev-parse REBASE_HEAD:first.txt)" ]]
  [[ -n "$(git ls-files -u -s -- third.txt)" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
}

@test "matrix/stash: coincidentally matching foreign stages on an unchanged path still refuse" {
  _fixture_stash_conflict
  _publish_stage first.txt 3
  # A real stash apply cannot produce unmerged stages that all MATCH the
  # rebase inputs on an unchanged path (Git would not conflict), so the
  # "make stage 2 and 3 match HEAD and REBASE_HEAD" variant is synthesized
  # on the unchanged path unrelated.txt with the base blob at stages 1-3.
  local base_blob
  base_blob=$(git rev-parse "$(git rev-parse REBASE_HEAD):unrelated.txt")
  { printf '100644 %s 1\t%s\0' "$base_blob" unrelated.txt
    printf '100644 %s 2\t%s\0' "$base_blob" unrelated.txt
    printf '100644 %s 3\t%s\0' "$base_blob" unrelated.txt; } > "$BATS_TEST_TMPDIR/matrix-packet"
  git update-index -z --index-info < "$BATS_TEST_TMPDIR/matrix-packet"

  run hug rbc-current -f
  assert_failure
  assert_output --partial "unrelated.txt"
  assert_output --partial "did not change this path relative to its base"
  run hug rbc-other -f
  assert_failure
  [[ -n "$(git ls-files -u -s -- unrelated.txt)" ]]
  [[ "$(git rev-parse :0:first.txt)" == "$(git rev-parse REBASE_HEAD:first.txt)" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
}

# -----------------------------------------------------------------------------
# Row: Relocated conflict
# -----------------------------------------------------------------------------

@test "matrix/relocated: renamed conflict stages are identified for manual resolution" {
  printf 'l1\nl2\nl3\nl4\nl5\nl6\nl7\n' > long.txt
  printf 'unrelated\n' > unrelated.txt
  git add long.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'l1\nl2\nl3\nl4\nl5\nl6\nTOPIC\n' > long.txt
  git add long.txt
  git commit -q -m 'topic: edit old path'
  git checkout -q main
  git mv long.txt long-renamed.txt
  printf 'l1\nl2\nl3\nl4\nl5\nl6\nMAIN\n' > long-renamed.txt
  git add long-renamed.txt
  git commit -q -m 'main: rename and edit'
  git checkout -q topic

  _pause_on_first
  [[ "$(git diff --name-only --diff-filter=U)" == "long-renamed.txt" ]]

  # The preview identifies the relocated path for manual resolution.
  run hug rbc-current --dry-run
  assert_failure
  assert_output --partial "long-renamed.txt"
  assert_output --partial "manual resolution"

  # A forced invocation leaves the relocated conflict fully intact.
  local stages_before head_before
  stages_before=$(_unmerged_hash)
  head_before=$(git rev-parse HEAD)
  run hug rbc-current -f
  assert_failure
  [[ "$(_unmerged_hash)" == "$stages_before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
}

# -----------------------------------------------------------------------------
# Row: A genuine interactive replay conflict
# -----------------------------------------------------------------------------

@test "matrix/eligibility: a conflicting pick marked edit (no amend marker) stays resolvable" {
  _fixture_std_history
  # Mark the CONFLICTING first pick as `edit`: Git records `edit <oid>` in
  # `done` before the replay completes, so the stop is a genuine replay
  # conflict with NO amend marker — side selection must work there.
  GIT_SEQUENCE_EDITOR="sed -i '1s/^pick/edit/'" _pause_on_first -i
  [[ ! -e "$(git rev-parse --git-path rebase-merge)/amend" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "first.txt" ]]

  local oid3
  oid3=$(git rev-parse :3:first.txt)
  run hug rbc-current -f
  # The conflicting edit pick RESOLVES (eligibility proven): Git commits it
  # and proceeds to the next pick's conflict, so plain mode reports the next
  # pause with Git's nonzero status.
  assert_failure 1
  assert_output --partial "paused at the next conflict"
  [[ "$(git rev-parse :0:first.txt)" == "$oid3" ]]
  [[ "$(cat first.txt)" == "topic-first" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "second.txt" ]]
}

@test "matrix/eligibility: a conflicting squash pick stays resolvable despite the amend marker" {
  # The first pick must be CLEAN so the stop lands on the squash itself:
  # the first pick edits third.txt, the squash pick conflicts on first.txt.
  printf 'base-first\n' > first.txt
  printf 'base-third\n' > third.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt third.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-third\n' > third.txt
  git add third.txt
  git commit -q -m 'topic: clean pick'
  printf 'topic-first\n' > first.txt
  git add first.txt
  git commit -q -m 'topic: squashed pick'
  git checkout -q main
  printf 'main-first\n' > first.txt
  git add first.txt
  git commit -q -m 'main: first'
  git checkout -q topic
  GIT_SEQUENCE_EDITOR="sed -i '2s/^pick/squash/'" _pause_on_first -i
  [[ "$(git diff --name-only --diff-filter=U)" == "first.txt" ]]

  run hug rbc-current -f
  assert_success
  assert_output --partial "Rebase complete"
  # The squash folded the resolved pick into the replayed first commit.
  [[ "$(cat first.txt)" == "topic-first" ]]
  [[ "$(cat third.txt)" == "topic-third" ]]
  [[ "$(git log --oneline main..topic | grep -c '')" -eq 1 ]]
}

@test "matrix/eligibility: an unrelated root commit replay with add/add (no stage 1) stays resolvable" {
  printf 'main-first\n' > first.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt unrelated.txt
  git commit -q -m 'main base'
  git checkout -q --orphan rooty
  git rm -q -rf . 2> /dev/null
  printf 'root-first\n' > first.txt
  git add first.txt
  git commit -q -m 'unrelated root commit'
  git checkout -q rooty

  # Replay the unrelated root commit ONTO main: add/add conflict on
  # first.txt with NO stage 1 (the replayed commit is a root commit).
  run git rebase --root --onto main --merge
  [[ "$status" -eq 1 ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "first.txt" ]]
  [[ "$(git ls-files -u -s -- first.txt | grep -c "	1	")" -eq 0 ]]

  local oid3
  oid3=$(git rev-parse :3:first.txt)
  run hug rbc-current -f
  assert_success
  assert_output --partial "Rebase complete"
  [[ "$(git rev-parse HEAD:first.txt)" == "$oid3" ]]
  [[ "$(git symbolic-ref --short HEAD 2> /dev/null || echo rooty)" == rooty ]]
}

# -----------------------------------------------------------------------------
# Row: Empty pick
# -----------------------------------------------------------------------------

# One-file feature commit: selecting stage 2 makes the replayed commit EMPTY.
_fixture_one_file_conflict() { # $@ = extra rebase arguments for the caller
  printf 'base-first\n' > first.txt
  printf 'base-second\n' > second.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt second.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  git add first.txt
  git commit -q -m 'topic: one file'
  git checkout -q main
  printf 'main-first\n' > first.txt
  git add first.txt
  git commit -q -m 'main: one file'
  git checkout -q topic
}

@test "matrix/empty-pick: drop policy completes without a new empty commit" {
  _fixture_one_file_conflict
  git rebase --merge --empty=drop main > /dev/null 2>&1 || true
  [[ -e "$(git rev-parse --git-path rebase-merge)/drop_redundant_commits" ]]

  run hug rbc-other -f
  assert_success
  assert_output --partial "Rebase complete"
  # Git dropped the now-empty commit: the rebased history holds only main's
  # side commit, with no duplicate empty commit appended.
  [[ "$(git log --format=%s main..topic)" == "" ]]
  [[ "$(cat first.txt)" == "main-first" ]]
}

@test "matrix/empty-pick: keep policy stops paused with the verified keep and skip guidance" {
  _fixture_one_file_conflict
  # `stop` spelling does not exist in git 2.43; `ask` records no drop policy.
  git rebase --merge --empty=ask main > /dev/null 2>&1 || true
  [[ ! -e "$(git rev-parse --git-path rebase-merge)/drop_redundant_commits" ]]

  run hug rbc-other -f
  assert_failure
  assert_output --partial "EMPTY"
  assert_output --partial "keep it as an empty commit"
  assert_output --partial "git commit --allow-empty -C REBASE_HEAD"
  assert_output --partial "hug rbc"
  assert_output --partial "hug rbs"
  # The state remains paused with no staged diff and no unmerged paths.
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  [[ -z "$(git diff --name-only --diff-filter=U)" ]]
  git diff --cached --quiet --no-relative --no-ext-diff --ignore-submodules=none HEAD --
  refute_output --partial "Rebase complete"
}

@test "matrix/empty-pick: the documented keep command preserves signoff and replays the subject" {
  _fixture_one_file_conflict
  git rebase --merge --empty=ask --signoff main > /dev/null 2>&1 || true

  run hug rbc-other -f
  assert_failure
  assert_output --partial "--signoff"
  # Run the documented manual keep command, then Hug's continue.
  git commit --allow-empty -C REBASE_HEAD --signoff
  run hug rbc
  assert_success
  # The replay subject is preserved and the requested signoff trailer kept.
  [[ "$(git log -1 --format=%s)" == "topic: one file" ]]
  [[ "$(git log -1 --format=%B)" == *"Signed-off-by"* ]]
  [[ ! -d "$(git rev-parse --git-path rebase-merge)" ]]
}

# -----------------------------------------------------------------------------
# Row: Empty recovery options
# -----------------------------------------------------------------------------

@test "matrix/recovery: signing key with a space renders quoted and is never evaluated" {
  _fixture_one_file_conflict
  local key_dir="$BATS_TEST_TMPDIR/key dir"
  mkdir -p "$key_dir"
  git rebase --merge --empty=ask -S"$key_dir/key.pub" main > /dev/null 2>&1 || true

  run hug rbc-other -f
  assert_failure
  # The suggested keep command renders the saved -S argument with %q (the
  # space is escaped), and the file was never evaluated (no execution).
  assert_output --partial 'git commit --allow-empty -C REBASE_HEAD'
  assert_output --partial 'key\ dir/key.pub'
}

@test "matrix/recovery: --no-gpg-sign under commit.gpgSign suggests --no-gpg-sign for the merge" {
  # Recreated-merge fixture with commit.gpgSign=true and a --no-gpg-sign
  # rebase: the empty-merge guidance must preserve the setting.
  _fixture_recreated_merge --empty=ask --no-gpg-sign
  git config commit.gpgSign true

  run hug rbc-other -f # recreated merge stop: stage 2 makes it empty
  assert_failure
  assert_output --partial "preserve BOTH parents"
  assert_output --partial "--no-gpg-sign"
}

@test "matrix/recovery: an SSH-signed manual keep produces a real signature" {
  command -v ssh-keygen > /dev/null || skip "ssh-keygen unavailable"
  _fixture_one_file_conflict
  local key_dir="$BATS_TEST_TMPDIR/ssh-key space"
  mkdir -p "$key_dir"
  ssh-keygen -t ed25519 -N '' -C 'rbc-matrix-test' -f "$key_dir/signing" > /dev/null 2>&1
  git config gpg.format ssh
  git config user.signingkey "$key_dir/signing.pub"
  git rebase --merge --empty=ask -S"$key_dir/signing.pub" main > /dev/null 2>&1 || true

  run hug rbc-other -f
  assert_failure
  assert_output --partial 'key\ space/signing.pub'

  # Run the documented manual keep command with the rendered argument.
  git commit --allow-empty -C REBASE_HEAD -S"$key_dir/signing.pub"
  run hug rbc
  assert_success
  # The resulting commit carries an actual (SSH) signature.
  git cat-file commit HEAD | grep -q '^gpgsig'
}

@test "matrix/recovery: commit-date overrides and custom trailers get manual-metadata guidance" {
  _fixture_one_file_conflict
  git rebase --merge --empty=ask --committer-date-is-author-date main > /dev/null 2>&1 || true
  run hug rbc-other -f
  assert_failure
  assert_output --partial "commit-date"

  # git 2.43 has no `git rebase --trailer`, so the sequencer's trailer
  # marker is placed manually to exercise the custom-trailer guidance.
  printf '%s\n' 'Signed-off-by: Tester <t@hug-scm.test>' \
    > "$(git rev-parse --git-path rebase-merge)/trailer"
  run hug rbc-other -f
  assert_failure
  assert_output --partial "--trailer"
}

# -----------------------------------------------------------------------------
# Row: Backend refusal
# -----------------------------------------------------------------------------

@test "matrix/backend: an apply-backend rebase gets manual hug rbc guidance" {
  _fixture_std_history
  run git rebase --apply main
  [[ "$status" -eq 1 ]]
  [[ -d "$(git rev-parse --git-path rebase-apply)" ]]

  run hug rbc-current -f
  assert_failure
  assert_output --partial "apply-backend"
  assert_output --partial "hug rbc"
  # The mail/apply state is untouched.
  [[ -d "$(git rev-parse --git-path rebase-apply)" ]]
  refute_output --partial "Rebase complete"
}

@test "matrix/backend: a standalone git am conflict never suggests hug rbc" {
  _fixture_std_history
  git checkout -q main
  git format-patch -1 --stdout topic > "$BATS_TEST_TMPDIR/am.patch"
  git am -3 "$BATS_TEST_TMPDIR/am.patch" > /dev/null 2>&1 || true
  [[ -e "$(git rev-parse --git-path rebase-apply/applying)" ]]

  local before
  before=$(_unmerged_hash)
  run hug rbc-current -f
  assert_failure
  run hug rbc-other -f
  assert_failure
  # The mail state is untouched and NEITHER picker suggests hug rbc.
  refute_output --partial "hug rbc"
  assert_output --partial "git am --continue"
  [[ "$(_unmerged_hash)" == "$before" ]]
  [[ -e "$(git rev-parse --git-path rebase-apply/applying)" ]]
}

# -----------------------------------------------------------------------------
# Row: Recreated merge
# -----------------------------------------------------------------------------

# Build the recreated-merge history and drive `git rebase --rebase-merges
# main [extra args]` to the recreated-merge stop, resolving every replay
# stop with the side-picker (the todo's pick order is Git's DAG-walk order,
# so the loop makes no assumption about which pick conflicts first). Leaves
# HEAD on topic paused at the merge stop; captures MERGE_M (original merge
# commit) and MERGE_HEAD_MS (replayed side).
_fixture_recreated_merge() {
  printf 'base\n' > merged.txt
  printf 'unrelated\n' > unrelated.txt
  mkdir -p nested && printf 'anchor\n' > nested/anchor
  git add merged.txt unrelated.txt nested/anchor
  git commit -q -m 'common'
  git checkout -q -b merge-side
  # merge-side changes ONLY merged.txt: at the recreated merge, stage 2
  # then reproduces the first parent's tree exactly (the empty state), and
  # stage 3 carries a real tree change.
  printf 'side\n' > merged.txt
  git add merged.txt
  git commit -q -m 'ms'
  git checkout -q main
  git checkout -q -b topic
  printf 'T1\n' > merged.txt
  printf 't1n\n' > t1-note
  git add merged.txt t1-note
  git commit -q -m 't1'
  git merge --no-edit merge-side > /dev/null 2>&1 || true
  printf 'merged\n' > merged.txt
  git add merged.txt
  git commit -q -m 'merge: combine'
  MERGE_M=$(git rev-parse HEAD)
  git checkout -q main
  printf 'main-ver\n' > merged.txt
  git add merged.txt
  git commit -q -m 'm1'
  git checkout -q topic

  git rebase --rebase-merges "$@" main > /dev/null 2>&1 || true
  local guard=0
  while [[ "$(tail -1 "$(git rev-parse --git-path rebase-merge)/done" 2> /dev/null)" != merge* ]]; do
    run hug rbc-current -f
    if [[ "$status" -ne 0 ]]; then
      # Plain mode reports each advanced replay stop with Git's status.
      [[ "$output" == *"paused at the next conflict"* ]] || {
        echo "fixture: replay stop refused unexpectedly: $output" >&2
        return 1
      }
    fi
    guard=$((guard + 1))
    if ((guard > 8)); then
      echo "fixture: never reached the recreated merge stop" >&2
      return 1
    fi
  done
  # Now paused at the recreated merge: merged.txt T1 vs side, MERGE_HEAD is
  # the replayed merge-side commit, REBASE_HEAD is the ORIGINAL merge.
  [[ "$(git diff --name-only --diff-filter=U)" == "merged.txt" ]]
  MERGE_HEAD_MS=$(git rev-parse MERGE_HEAD)
  [[ "$(git rev-parse REBASE_HEAD)" == "$MERGE_M" ]]
}

@test "matrix/recreated-merge: stage 3 continues, completes, and preserves both parents" {
  _fixture_recreated_merge

  # The contextual banner names the recreated-merge mapping for the side.
  run hug rbc-current --dry-run
  assert_success
  assert_output --partial "recreated merge"

  run hug rbc-current -f
  assert_success
  assert_output --partial "Rebase complete"
  # The selected (stage 3) content landed and the merge commit kept BOTH
  # parents: first parent is the rebased topic, second is the replayed side.
  [[ "$(cat merged.txt)" == "side" ]]
  [[ "$(git rev-parse HEAD^2)" == "$MERGE_HEAD_MS" ]]
  [[ -n "$(git rev-parse HEAD^1)" ]]
}

@test "matrix/recreated-merge: stage 2 stops with both heads and manual recovery keeps them" {
  _fixture_recreated_merge
  local head_before
  head_before=$(git rev-parse HEAD)

  run hug rbc-other --dry-run
  assert_success
  assert_output --partial "recreated merge"

  # Stage 2 reproduces the first parent's tree: Hug stops with MERGE_HEAD
  # and the sequencer intact, pointing at the documented recovery.
  run hug rbc-other -f
  assert_failure
  assert_output --partial "first parent"
  assert_output --partial "git commit --allow-empty --edit -C REBASE_HEAD"
  assert_output --partial "hug rbc"
  [[ "$(git rev-parse MERGE_HEAD)" == "$MERGE_HEAD_MS" ]]
  [[ "$(git rev-parse REBASE_HEAD)" == "$MERGE_M" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  refute_output --partial "Rebase complete"

  # Run the documented manual recovery, then Hug's continue.
  GIT_EDITOR=true git commit --allow-empty --edit -C REBASE_HEAD
  run hug rbc
  assert_success
  # The same two parents, the original message, and an empty first-parent
  # diff (the tree matches the first parent).
  [[ "$(git rev-parse HEAD^2)" == "$MERGE_HEAD_MS" ]]
  [[ "$(git log -1 --format=%s)" == "merge: combine" ]]
  git diff --quiet HEAD^1 HEAD
  [[ ! -d "$(git rev-parse --git-path rebase-merge)" ]]
}

@test "matrix/recreated-merge: re-invocation at the pending empty state keeps the merge-form guidance" {
  # Regression (plan line 163): "A re-invocation after staging must still
  # recognize either empty state and give the same recovery guidance." The
  # first invocation at an empty recreated merge prints the
  # both-parents-preserving keep command; a re-invocation at the SAME
  # pending state used to degrade to the generic recover-manually message —
  # and generic `git rebase --continue` there is exactly the probed Git
  # hazard that silently drops the merge. The reader downgrades kind to
  # manual-rebase once the unmerged snapshot empties, so the guidance must
  # key off `action == merge`, not kind alone.
  _fixture_recreated_merge

  run hug rbc-other -f
  assert_failure
  assert_output --partial "preserve BOTH parents"
  assert_output --partial "git commit --allow-empty --edit -C REBASE_HEAD"

  # Re-invocation at the SAME pending state.
  run hug rbc-other -f
  assert_failure
  assert_output --partial "preserve BOTH parents"
  assert_output --partial "git commit --allow-empty --edit -C REBASE_HEAD"
  assert_output --partial "hug rbc"
  refute_output --partial "recover manually"
  refute_output --partial "Rebase complete"

  # MERGE_HEAD and the sequencer state stay intact across both invocations.
  [[ "$(git rev-parse MERGE_HEAD)" == "$MERGE_HEAD_MS" ]]
  [[ "$(git rev-parse REBASE_HEAD)" == "$MERGE_M" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
}

# -----------------------------------------------------------------------------
# Task 3: help and discovery
#
# The help surface must work where the side-pickers cannot: outside ANY
# repository the user's entry points are `hug help rbc-current` /
# `hug help rbc-other` (git-hughelp) and the installed `git-rbc-*` scripts'
# own --help / --search-meta (command discovery). The help must explain the
# SAME side mapping as the runtime banner (both Git checkout flags and both
# index stages) and the --force script authorization.
# -----------------------------------------------------------------------------

@test "help/discovery: installed scripts answer --help and --search-meta outside a repo" {
  cd "$BATS_TEST_TMPDIR"
  run git-rbc-current --help
  assert_success
  # Both Git flags and both index stages (the shared side mapping).
  assert_output --partial "--theirs"
  assert_output --partial "--ours"
  assert_output --partial "index stage 3"
  assert_output --partial "index stage 2"
  # --force is the explicit script authorization.
  assert_output --partial "--force"
  assert_output --partial "script authorization"
  # Flag documentation required by the plan.
  assert_output --partial "the same index stage" # --all repeats an index stage
  assert_output --partial "Preview the CURRENT stop" # --dry-run is a current-stop preview
  assert_output --partial "Suppress ordinary progress" # --quiet
  run git-rbc-current --search-meta
  assert_success
  assert_output --partial 'category = ["rebase"]'

  run git-rbc-other --help
  assert_success
  assert_output --partial "--theirs"
  assert_output --partial "--ours"
  assert_output --partial "index stage 3"
  assert_output --partial "index stage 2"
  assert_output --partial "--force"
  assert_output --partial "script authorization"
  assert_output --partial "the same index stage"
  assert_output --partial "Preview the CURRENT stop"
  assert_output --partial "Suppress ordinary progress"
  run git-rbc-other --search-meta
  assert_success
  assert_output --partial 'category = ["rebase"]'
}

@test "help/discovery: hug help rbc-current and hug help rbc-other work outside a repo" {
  cd "$BATS_TEST_TMPDIR"
  run hug help rbc-current
  assert_success
  assert_output --partial "hug rbc-current"
  assert_output --partial "--theirs"
  assert_output --partial "--ours"
  assert_output --partial "script authorization"
  run hug help rbc-other
  assert_success
  assert_output --partial "hug rbc-other"
  assert_output --partial "--theirs"
  assert_output --partial "--ours"
  assert_output --partial "script authorization"
}

@test "help/discovery: the picker help form works inside a repository (-h)" {
  # `-h` is the green in-repo help form; the long `--help` form is intercepted
  # by git's dispatcher (man routing — documented characterization in
  # test_pathspec_conformance.bats "--help via dispatcher hits git man routing").
  run hug rbc-current -h
  assert_success
  assert_output --partial "--theirs"
  assert_output --partial "--ours"
  assert_output --partial "script authorization"
  run hug rbc-other -h
  assert_success
  assert_output --partial "--theirs"
  assert_output --partial "--ours"
  assert_output --partial "script authorization"
}

@test "help/discovery: the rebase reference pins the shared side mapping" {
  # Static markdown cannot source rbc_side_description, so pin the
  # load-bearing strings here: the reference must keep "index stage 3"
  # together with --theirs and "index stage 2" together with --ours (the
  # same mapping the help, the banner, and rb's guidance print).
  local doc="$BATS_TEST_DIRNAME/../../docs/commands/rebase.md"
  [[ -f "$doc" ]] || {
    echo "rebase reference missing at $doc" >&2
    return 1
  }
  grep -Eq -- 'index stage 3.*--theirs|--theirs.*index stage 3' "$doc" || {
    echo "rebase reference lost the stage 3 / --theirs side mapping" >&2
    return 1
  }
  grep -Eq -- 'index stage 2.*--ours|--ours.*index stage 2' "$doc" || {
    echo "rebase reference lost the stage 2 / --ours side mapping" >&2
    return 1
  }
}
