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

# -----------------------------------------------------------------------------
# Refusal and flag surface (coverage-audit rows)
#
# The two most common picker misfires: invoked where NO rebase is paused, and
# invoked with a mistyped option. Both must fail loudly and leave the
# repository untouched.
# -----------------------------------------------------------------------------

@test "refusal: both pickers fail cleanly when no rebase is paused in this worktree" {
  # Value: protects=the kind=none refusal in _rbc_resolve_once — the single
  #   most common picker invocation (no rebase running, or the rebase already
  #   finished); fails_when=a refactor lets kind=none slip past the refusal
  #   into the resolver's OID-width arithmetic (confusing crash) or turns the
  #   misfire into a silent zero exit on a danger-tier command;
  #   why_new=the suite pins the merge/apply-rebase/am/unsupported/manual
  #   refusals but never kind=none ("No rebase is paused" appears nowhere in
  #   tests/), and main shipped no picker tests at all;
  #   seam=none; no_claim=does not distinguish a never-started rebase from a
  #   finished one (both are the same none state by design).
  local head_before index_before
  head_before=$(git rev-parse HEAD)
  index_before=$(git ls-files -s | git hash-object --stdin)

  # -f proves force does not bypass the no-rebase refusal.
  run hug rbc-current -f
  assert_failure
  assert_output --partial "No rebase is paused in this worktree"
  assert_output --partial "hug rb"
  run hug rbc-other -f
  assert_failure
  assert_output --partial "No rebase is paused in this worktree"

  # Nothing was created, staged, or moved by either misfire.
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(git ls-files -s | git hash-object --stdin)" == "$index_before" ]]
  [[ ! -d "$(git rev-parse --git-path rebase-merge)" ]]
}

@test "flag parsing: an unknown option is refused and leaves the paused stop untouched" {
  # Value: protects=the leftover-args check in git-rbc-current/git-rbc-other
  #   (the --all pre-consumption + parse_common_flags handoff);
  #   fails_when=that handoff regresses and a mistyped flag (e.g. --al) is
  #   silently IGNORED on a danger-tier command, so the live side pick runs
  #   when the user asked for something else;
  #   why_new=the -fq test covers only the happy combined-flag path, main
  #   shipped no picker tests, and test_hug-cli-flags tests the parser in
  #   isolation — not this script's leftover-check integration;
  #   seam=none; no_claim=does not pin getopt's fallback internals beyond the
  #   pass-through the script relies on.
  _fixture_linked_paused
  local before after
  before=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)

  run hug -C "$LINKED/nested" rbc-current --al -f
  assert_failure
  assert_output --partial "Unknown option"
  run hug -C "$LINKED/nested" rbc-other --bogus -f
  assert_failure
  assert_output --partial "Unknown option"

  after=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  [[ "$before" == "$after" ]]
}

@test "flag parsing: tokens after -- are refused (the resolver takes no paths)" {
  # Value: protects=the end-of-options stop in the --all pre-consumption
  #   loop of git-rbc-current/git-rbc-other;
  #   fails_when=the loop consumes flag-looking tokens AFTER the `--`
  #   separator — `hug rbc-current -f -- --all` would silently authorize a
  #   FULL batch (live-reproduced: the bare loop swallowed `--all`, ran the
  #   whole rebase to completion, and printed "Rebase complete");
  #   why_new=the unknown-option row only covers a MISTYPED flag before --;
  #   the separator contract (everything after -- is data, and this resolver
  #   takes no data) had no test at all;
  #   seam=none; no_claim=does not pin parse_common_flags' own -- handling.
  _fixture_linked_paused
  local before after
  before=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)

  run hug -C "$LINKED/nested" rbc-current -f -- --all
  assert_failure
  assert_output --partial "Unknown option"
  run hug -C "$LINKED/nested" rbc-other -f -- --all
  assert_failure
  assert_output --partial "Unknown option"
  run hug -C "$LINKED/nested" rbc-current -f -- stray-path
  assert_failure
  assert_output --partial "Unknown option"

  # A RECOGNIZED flag AFTER `--` is rejected BY ITS OWN NAME (it is
  # positional data, never a flag); a recognized flag BEFORE `--` keeps
  # working (conventional getopt: `-f --` is `-f`), and a mixed case names
  # the post-separator token, not the pre-separator flag.
  run hug -C "$LINKED/nested" rbc-current -f -- -f
  assert_failure
  assert_output --partial "Unknown option: -f"
  run hug -C "$LINKED/nested" rbc-other -f -- --dry-run
  assert_failure
  assert_output --partial "Unknown option: --dry-run"

  # Nothing was resolved by any of the misfires.
  after=$(snapshot_conflict "$LINKED" first.txt REBASE_HEAD)
  [[ "$before" == "$after" ]]
}

@test "flag parsing: a bare -- after flags is a valid invocation (getopt semantics)" {
  # Value: protects=the end-of-options stop's positive contract in
  #   git-rbc-current/git-rbc-other (flags before `--` parse; the separator
  #   itself is consumed; the live resolution runs);
  #   fails_when=the boundary fix over-rejects — naming a PRE-separator
  #   flag (e.g. `-f`) as unknown whenever a `--` is present, as the first
  #   boundary revision did (live-verified regression: `-f --` exited 1
  #   with "Unknown option: -f");
  #   why_new=the rejection row only pins that post-`--` tokens refuse; the
  #   valid-invocation half of the contract had no test, so the over-reject
  #   regression slipped through it;
  #   seam=none; no_claim=does not pin parse_common_flags' own -- handling.
  _fixture_linked_paused

  run hug -C "$LINKED/nested" rbc-current -f --
  assert_failure
  assert_output --partial "Resolving"
  refute_output --partial "Unknown option"

  # The resolution actually ran: first.txt took stage 3 and the rebase
  # paused at the second conflict. rbc-other -f then completes it.
  run git -C "$LINKED" show HEAD:first.txt
  assert_success
  assert_output "topic-first"
  run hug -C "$LINKED/nested" rbc-other -f --
  assert_success
  assert_output --partial "Rebase complete"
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
    if [[ "$s" == "$stage" ]]; then
      printf '%s\n' "$m"
      break
    fi
  done)
  git cat-file blob "$oid" > "$path"
  {
    printf '0 %0*d\t%s\0' 40 0 "$path"
    printf '%s %s 0\t%s\0' "$mode" "$oid" "$path"
  } > "$BATS_TEST_TMPDIR/matrix-packet"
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
  [[ "$(GIT_LITERAL_PATHSPECS=1 git ls-files -u -s -z -- "$fn" | tr -d '\0' |
    grep -cF "100755 $oid3 3"$'\t')" -eq 1 ]]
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
  [[ "$(GIT_LITERAL_PATHSPECS=1 git ls-files -s -z -- "$fn" | tr -d '\0' |
    grep -cF "100755 $oid3 0"$'\t')" -eq 1 ]]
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

@test "matrix/gitlink: a gitlink side entry is refused for manual resolution" {
  # Value: protects=_rbc_split_resolvable's 160000 gate — the branch that
  #   keeps the resolver from checking out a submodule pointer like a blob;
  #   fails_when=the mode gate regresses and the resolver treats the gitlink
  #   as a resolvable entry (the clear refusal reason is lost and git checkout
  #   misbehaves on the submodule path);
  #   why_new=the missing-stage row covers the ABSENT side but no test feeds
  #   mode 160000 into the gate; the three-stage record is synthesized with
  #   update-index --index-info exactly as the foreign-stages row synthesizes
  #   its stages (the index shape a real submodule-pointer conflict carries);
  #   seam=none; no_claim=does not clone a real submodule — only the index
  #   mode the gate reads is under test.
  _fixture_std_history
  _pause_on_first

  # A second unresolved path whose every side is a gitlink: base, main's
  # pointer, and topic's pointer — distinct OIDs, all mode 160000.
  local base_lk main_lk topic_lk
  base_lk=0123456789012345678901234567890123456789
  main_lk=fedcba9876543210fedcba9876543210fedcba98
  topic_lk=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
  {
    printf '160000 %s 1\tsm\0' "$base_lk"
    printf '160000 %s 2\tsm\0' "$main_lk"
    printf '160000 %s 3\tsm\0' "$topic_lk"
  } > "$BATS_TEST_TMPDIR/gitlink-packet"
  git update-index -z --index-info < "$BATS_TEST_TMPDIR/gitlink-packet"
  [[ -n "$(git ls-files -u -s -- sm)" ]]

  # Both sides must refuse (each requested side is a gitlink), and the
  # refusal happens BEFORE any checkout: first.txt stays unmerged.
  run hug rbc-current -f
  assert_failure
  assert_output --partial "sm"
  assert_output --partial "gitlink"
  run hug rbc-other -f
  assert_failure
  assert_output --partial "gitlink"
  [[ -n "$(git ls-files -u -s -- first.txt)" ]]
  refute_output --partial "Resolving"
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
  {
    printf '0 %0*d\t%s\0' 40 0 name
    printf '100644 %s 0\t%s\0' "$blob" name
  } > "$BATS_TEST_TMPDIR/matrix-packet"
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
  {
    printf '0 %0*d\t%s\0' 40 0 name/child
    printf '100644 %s 0\t%s\0' "$blob" name/child
  } > "$BATS_TEST_TMPDIR/matrix-packet"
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

@test "matrix/collisions: a symlink at a conflict path's parent directory blocks before checkout" {
  # Value: protects=_rbc_fs_path_block's symlink-parent branch (it runs in the
  #   read-only preflight AND in the per-path pre-checkout recheck);
  #   fails_when=the check regresses and `git checkout` FOLLOWS the symlink,
  #   writing the chosen blob OUTSIDE the worktree through the link target;
  #   why_new=the collisions row covers the directory-at-path obstruction and
  #   both index-collision directions, but no test makes a conflict path's
  #   PARENT a symlink ("symlink" appears nowhere in tests/);
  #   seam=none; no_claim=does not cover a symlink AT the conflict path (git
  #   records that as a mode-120000 blob, a different gate).
  mkdir -p d
  printf 'base-first\n' > d/first.txt
  printf 'unrelated\n' > unrelated.txt
  git add d/first.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-first\n' > d/first.txt
  git commit -q -am 'topic: nested side'
  git checkout -q main
  printf 'main-first\n' > d/first.txt
  git commit -q -am 'main: nested side'
  git checkout -q topic

  _pause_on_first
  [[ "$(git diff --name-only --diff-filter=U)" == "d/first.txt" ]]

  # AFTER the pause: the conflict path's parent directory becomes a symlink.
  # The index keeps the unmerged stages — only the worktree shape changes.
  local target="$BATS_TEST_TMPDIR/symlink-target"
  rm -rf "$target" && mkdir -p "$target"
  rm -rf d
  ln -s "$target" d

  local unmerged_before head_before
  unmerged_before=$(git diff --name-only --diff-filter=U)
  head_before=$(git rev-parse HEAD)

  # Preview identifies the obstruction; force refuses too — preflight runs
  # before ANY checkout in both modes.
  run hug rbc-current --dry-run
  assert_failure
  assert_output --partial "a symlink occupies the parent directory"
  assert_output --partial "d/first.txt"
  run hug rbc-current -f
  assert_failure
  assert_output --partial "a symlink occupies the parent directory"

  # Nothing was written through the link (the target stays empty), the stop
  # keeps its unmerged stage records, and no stage 0 was published.
  [[ -z "$(ls -A "$target")" ]]
  [[ -L d ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "$unmerged_before" ]]
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
}

# -----------------------------------------------------------------------------
# Row: awk capability probe (NUL-record join)
#
# The collision join relies on `awk -v RS='\0'` enumerating NUL records.
# Busybox-class awk builds stop at the first NUL byte and yield only the
# FIRST record per file — the join then silently misses every collision
# (fail-open). The join therefore PROBES awk once per invocation and fails
# the stop closed (operational error, manual recovery) when the probe fails.
# -----------------------------------------------------------------------------

@test "matrix/awk: a first-record-only awk fails the collision join closed" {
  # The indexed-ancestor collision history (conflict on name/child; see the
  # ancestor row above): a correct awk must block this stop with the
  # collision reason, so the only way this row can pass under the broken
  # awk is the capability probe — a silently empty collision set resolves.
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

  # Plant the REAL directory/file collision: stage 0 at the parent path.
  # (-w so the blob object exists and plain `git diff` stays usable.)
  local blob
  blob=$(printf 'obstacle-ancestor\n' | git hash-object -w --stdin)
  {
    printf '0 %0*d\t%s\0' 40 0 name
    printf '100644 %s 0\t%s\0' "$blob" name
  } > "$BATS_TEST_TMPDIR/matrix-packet"
  git update-index -z --index-info < "$BATS_TEST_TMPDIR/matrix-packet"
  [[ "$(git diff --name-only --diff-filter=U)" == "name/child" ]]

  # Sanity: the stock awk still reports the planted collision (fixture valid).
  run hug rbc-current --dry-run
  assert_failure
  assert_output --partial "across a directory/file boundary"

  # Now swap in a busybox-class awk: RS='\0' never takes effect, so only
  # the FIRST NUL record of each input survives. Emulated faithfully by
  # truncating each input to its first NUL record (sed -z '1q') and running
  # the REAL awk on the result — program semantics (NR, END, exit) behave
  # exactly as a busybox awk would under this failure.
  local real_awk shim_dir
  real_awk=$(command -v awk)
  shim_dir="$BATS_TEST_TMPDIR/awk-shim"
  rm -rf "$shim_dir" && mkdir -p "$shim_dir"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'real=%q\n' "$real_awk"
    printf 'v1=""\n'
    printf 'if [[ "${1:-}" == "-v" ]]; then v1="$2"; shift 2; fi\n'
    printf 'prog="$1"; shift\n'
    printf 'if [[ $# -eq 0 ]]; then\n'
    printf '  sed -z "1q" | "$real" ${v1:+-v "$v1"} "$prog"\n'
    printf '  exit $?  # shellcheck disable=SC2319\n'
    printf 'fi\n'
    printf 'tmps=()\n'
    printf 'for f in "$@"; do\n'
    printf '  t=$(mktemp "${TMPDIR:-/tmp}/awk-shim.XXXXXXXX")\n'
    printf '  sed -z "1q" "$f" > "$t"\n'
    printf '  tmps+=("$t")\n'
    printf 'done\n'
    printf '"$real" ${v1:+-v "$v1"} "$prog" "${tmps[@]}"\n'
    printf 'rc=$?\n'
    printf 'rm -f "${tmps[@]}"\n'
    printf 'exit "$rc"  # shellcheck disable=SC2319\n'
  } > "$shim_dir/awk"
  chmod +x "$shim_dir/awk"

  local unmerged_before step_before
  unmerged_before=$(_unmerged_hash)
  step_before=$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")

  # BOTH preview and force must refuse with the operational diagnostic
  # (fail closed) instead of silently missing the planted collision.
  PATH="$shim_dir:$PATH" run hug rbc-current --dry-run
  assert_failure
  assert_output --partial "collision join"
  PATH="$shim_dir:$PATH" run hug rbc-current -f
  assert_failure
  assert_output --partial "collision join"
  refute_output --partial "across a directory/file boundary"

  # The stop is untouched: stages, step, and sequencer state intact.
  [[ "$(_unmerged_hash)" == "$unmerged_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  refute_output --partial "Resolving"
}

# -----------------------------------------------------------------------------
# Row: Byte-safe snapshot parsing (invalid-UTF-8 path bytes)
#
# Git index paths are arbitrary bytes; a path may end in a byte that is
# INVALID in the ambient UTF-8 locale. bash's `read` drops such records
# under UTF-8 locales (probed on this host: bash 5.2 under C.UTF-8 yields
# ZERO paths where LC_ALL=C yields one), so the parser runs with LC_ALL=C
# and a nonempty snapshot that parses to zero paths is an operational
# error — never a silently empty plan.
# -----------------------------------------------------------------------------

@test "matrix/bytes: a conflict path ending in an invalid UTF-8 byte is parsed, not dropped" {
  local fn=$'odd\xc3'
  # Raw-byte comparisons in THIS test need unquoted path output; the resolver
  # itself always reads -z (never quoted), so this is fixture-only.
  git config core.quotePath false
  printf 'base\n' > "$fn"
  printf 'unrelated\n' > unrelated.txt
  git add "$fn" unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic\n' > "$fn"
  printf 'topic-note\n' > topic-note.txt
  git add "$fn" topic-note.txt
  git commit -q -m 'topic: odd-byte side'
  git checkout -q main
  printf 'main\n' > "$fn"
  git add "$fn"
  git commit -q -m 'main: odd-byte side'
  git checkout -q topic

  run git rebase --merge main
  [[ "$status" -eq 1 ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "$fn" ]]

  # The preview parses the odd-byte path and lists it (raw bytes preserved
  # through the reader, the parser, and the %q rendering).
  run hug rbc-current --dry-run
  assert_success
  assert_output --partial "odd"
  assert_output --partial "current"

  # The live pick lands stage 3 for the odd-byte path and completes.
  local oid3
  oid3=$(git rev-parse ":3:$fn")
  run hug rbc-current -f
  assert_success
  assert_output --partial "Rebase complete"
  [[ "$(git rev-parse "HEAD:$fn")" == "$oid3" ]]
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
  _install_hook post-checkout << HOOK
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
  _install_hook post-checkout << HOOK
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
  _install_hook post-checkout << HOOK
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
# Row: Post-publication input-ID comparison
#
# The index write can fire a post-index-change hook BETWEEN `git
# update-index` and the staged-state re-read. The pre-publication check
# compares the FULL captured identity, but the post-publication checkpoint
# used to compare step+oid only — a hook that moved HEAD to a SAME-TREE
# commit (or consumed the merge input) would slip through into
# continuation. This row emulates the hostile hook with a fixture-local
# git shim (probed: post-index-change does not fire on `git update-index`
# on git 2.43, so the hook cannot be triggered live).
# -----------------------------------------------------------------------------

@test "matrix/hook: a same-tree HEAD move during the index write stops Hug before continuation" {
  _fixture_std_history
  _pause_on_first
  # The decoy: a DIFFERENT commit with the SAME tree as the stopped HEAD.
  local decoy
  decoy=$(git commit-tree HEAD^{tree} -p HEAD^ -m 'post-index decoy')

  # Fixture-local git shim (mirrored exec-path — the only interception
  # that reaches the resolver, which git launches as an alias child with
  # exec-path-first PATH): delegate everything, but after a SUCCESSFUL
  # `git update-index` move HEAD to the decoy — exactly what a hostile
  # post-index-change hook could do between publication and re-read.
  local real real_exec shim_dir
  real="$(type -P git)"
  real_exec="$(git --exec-path)"
  shim_dir="$BATS_TEST_TMPDIR/post-index-shim"
  rm -rf "$shim_dir" && mkdir -p "$shim_dir"
  ln -s "$real_exec"/* "$shim_dir"/ 2> /dev/null
  rm -f "$shim_dir/git"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'real=%q\n' "$real"
    printf 'if [[ "$1" == update-index ]]; then\n'
    printf '  "$real" "$@"\n'
    printf '  rc=$?\n'
    printf '  if ((rc == 0)); then "$real" update-ref HEAD "$RBC_DECOY"; fi\n'
    printf '  exit "$rc"  # shellcheck disable=SC2319\n'
    printf 'fi\n'
    printf 'exec "$real" "$@"\n'
  } > "$shim_dir/git"
  chmod +x "$shim_dir/git"

  local step_before stopped_before
  step_before=$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")
  stopped_before=$(cat "$(git rev-parse --git-path rebase-merge)/stopped-sha")

  GIT_EXEC_PATH="$shim_dir" RBC_DECOY="$decoy" run hug rbc-current -f
  assert_failure
  assert_output --partial "changed while staging"
  refute_output --partial "Rebase complete"

  # Hug stopped BEFORE continuation: the hook's HEAD move is preserved for
  # inspection, the selected stage stays published, and the sequencer is
  # intact at the same stop.
  [[ "$(git rev-parse HEAD)" == "$decoy" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "$step_before" ]]
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/stopped-sha")" == "$stopped_before" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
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
# Row: --all into a blocked later stop
#
# The batch must NOT report completion when a LATER stop needs manual
# resolution: the first stop resolves, the batch halts at the blocked stop
# with the blocked plan, and that stop's stage records stay untouched.
# -----------------------------------------------------------------------------

@test "matrix/all-blocked: a later modify/delete stop halts the batch with the blocked plan" {
  # Stop 1 conflicts on first.txt (both sides changed it); stop 2 is a
  # modify/delete on second.txt (topic's pick DELETES it, main edits it) —
  # stage 3 is missing there, so the current side is blocked at stop 2.
  printf 'base-first\n' > first.txt
  printf 'base-second\n' > second.txt
  printf 'unrelated\n' > unrelated.txt
  git add first.txt second.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  printf 'topic-first\n' > first.txt
  printf 'topic-note-1\n' > topic-first-note.txt
  git add first.txt topic-first-note.txt
  git commit -q -m 'topic: first side'
  git rm -q second.txt
  printf 'topic-note-2\n' > topic-second-note.txt
  git add topic-second-note.txt
  git commit -q -m 'topic: delete second'
  git checkout -q main
  printf 'main-first\n' > first.txt
  printf 'main-second\n' > second.txt
  git add first.txt second.txt
  git commit -q -m 'main: both conflict files'
  git checkout -q topic
  _pause_on_first
  [[ "$(git diff --name-only --diff-filter=U)" == "first.txt" ]]

  run hug rbc-current --all -f
  assert_failure 1
  assert_output --partial "second.txt"
  assert_output --partial "no stage 3 entry"
  assert_output --partial "Paths that require manual resolution"
  refute_output --partial "Rebase complete"

  # Stop 1 WAS resolved (stage 3 landed); the batch then halted at stop 2
  # with the modify/delete stages intact (stages 1 and 2, no stage 3) and
  # the sequencer still paused.
  [[ "$(cat first.txt)" == "topic-first" ]]
  [[ -n "$(git ls-files -u -s -- second.txt)" ]]
  [[ "$(git ls-files -u -s -- second.txt | grep -c $'\t3\t')" -eq 0 ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
}

# -----------------------------------------------------------------------------
# Row: Padded msgnum (decimal canonicalization)
#
# The step counter is a decimal FILE value; Git writes "8", but a foreign
# tool could leave "08" behind. The step-increase gates compare with `-gt`,
# and bash arithmetic treats a leading zero as OCTAL — `[[ 9 -gt 08 ]]` is
# an arithmetic ERROR (evaluates false), so the batch would misclassify a
# genuinely verified later stop. The reader canonicalizes the step
# (10#-forced) at capture.
# -----------------------------------------------------------------------------

@test "matrix/msgnum: a padded step value still classifies the verified later stop" {
  # Nine INDEPENDENT file conflicts (each topic commit edits its own file,
  # which a separate main commit also edits) — so every stop conflicts, the
  # batch resolves stops 1..7 one at a time, the fixture pads stop 8's
  # msgnum to "08", and the batch must still classify stop 9 as the
  # verified next conflict.
  local i
  for i in 1 2 3 4 5 6 7 8 9; do
    printf "base-%s\n" "$i" > "f$i.txt"
  done
  printf 'unrelated\n' > unrelated.txt
  git add f1.txt f2.txt f3.txt f4.txt f5.txt f6.txt f7.txt f8.txt f9.txt unrelated.txt
  git commit -q -m 'common'
  git checkout -q -b topic
  for i in 1 2 3 4 5 6 7 8 9; do
    printf "topic-%s\n" "$i" > "f$i.txt"
    printf 'note-%s\n' "$i" > "topic-note-$i.txt"
    git add "f$i.txt" "topic-note-$i.txt"
    git commit -q -m "topic: $i"
  done
  git checkout -q main
  for i in 1 2 3 4 5 6 7 8 9; do
    printf "main-%s\n" "$i" > "f$i.txt"
    git add "f$i.txt"
    git commit -q -m "main: $i"
  done
  git checkout -q topic

  _pause_on_first
  for i in 1 2 3 4 5 6 7; do
    run hug rbc-current -f
    assert_failure 1
    assert_output --partial "paused at the next conflict"
  done
  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/msgnum")" == "8" ]]

  # The foreign pad: stop 8's step becomes "08" while the rebase identity
  # is otherwise untouched.
  printf '08\n' > "$(git rev-parse --git-path rebase-merge)/msgnum"

  run hug rbc-current --all -f
  assert_success
  assert_output --partial "Rebase complete"
  # Every side pick landed its own topic version.
  [[ "$(cat f9.txt)" == "topic-9" ]]
  [[ "$(cat f8.txt)" == "topic-8" ]]
  [[ "$(git symbolic-ref --short HEAD)" == topic ]]
  [[ ! -d "$(git rev-parse --git-path rebase-merge)" ]]
}

# -----------------------------------------------------------------------------
# Row: Autostash conflict
# -----------------------------------------------------------------------------

@test "matrix/autostash: post-rebase pop conflict reports residual conflicts, not a stop classification" {
  _fixture_std_history
  # An unstaged edit to the SECOND conflict file on topic, before the rebase
  # starts (autostash will carry it and re-apply it after the replay).
  printf 'unstashed-edit\n' >> second.txt
  _pause_on_first --autostash

  run hug rbc-other --all -f
  assert_failure
  # The rebase ENDED (state gone); only the autostash re-application
  # conflicted. The residual-conflicts wording mirrors rb_report_outcome's
  # — never the "(none; last action: unknown)" stop misclassification.
  assert_output --partial "conflicts remain after the rebase ended"
  assert_output --partial "git status"
  refute_output --partial "last action: unknown"
  refute_output --partial "cannot continue automatically"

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
# Row: Deliberate edit pause reached THROUGH continuation
#
# Resolving stop 1 lets Git run INTO a deliberate `edit` pause (the amend
# marker of the replayed pick). That pause must follow the deliberate-pause
# contract (plain mode returns Git's verbatim status and reports the pause;
# batch mode reports an incomplete batch) — NOT the empty-pending-state
# branches, whose "staged tree at this stop is EMPTY" message would misread
# the by-design pause as a broken state.
# -----------------------------------------------------------------------------

# History whose FIRST pick conflicts (first.txt) and whose SECOND pick is a
# clean `edit` pick (third.txt): resolving the conflict continues Git into
# the deliberate amend pause.
_fixture_edit_after_conflict() {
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
}

@test "matrix/edit-pause: continuing into a deliberate edit pause reports the pause in plain mode" {
  _fixture_edit_after_conflict
  GIT_SEQUENCE_EDITOR="sed -i '2s/^pick/edit/'" _pause_on_first -i

  run hug rbc-current -f
  # Plain mode: a deliberate pause is a NORMAL stop for Git — Git's own
  # zero status is preserved, and the pause is reported, never misread as
  # an empty staged tree.
  assert_success
  assert_output --partial "paused deliberately"
  assert_output --partial "edit action"
  refute_output --partial "staged tree at this stop is EMPTY"
  # The amend marker proves the stop is the deliberate pause.
  [[ -e "$(git rev-parse --git-path rebase-merge)/amend" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]
  refute_output --partial "Rebase complete"
}

@test "matrix/edit-pause: continuing into a deliberate edit pause leaves the batch incomplete" {
  _fixture_edit_after_conflict
  GIT_SEQUENCE_EDITOR="sed -i '2s/^pick/edit/'" _pause_on_first -i

  run hug rbc-current --all -f
  assert_failure 1
  assert_output --partial "paused deliberately"
  assert_output --partial "incomplete"
  refute_output --partial "staged tree at this stop is EMPTY"
  refute_output --partial "Rebase complete"
}

@test "matrix/edit-pause: a fresh invocation at a paused edit reports the deliberate pause" {
  _fixture_edit_pause # clean pick marked edit -> amend marker, clean tree
  local amend_before
  amend_before=$(cat "$(git rev-parse --git-path rebase-merge)/amend")

  run hug rbc-current -f
  assert_failure
  assert_output --partial "paused deliberately"
  assert_output --partial "edit action"
  refute_output --partial "staged tree at this stop is EMPTY"

  [[ "$(cat "$(git rev-parse --git-path rebase-merge)/amend")" == "$amend_before" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]

  # The routing is side-independent: the OTHER picker at the same pause
  # reports the deliberate pause too (state-matrix cell edit-pause × other).
  run hug rbc-other -f
  assert_failure
  assert_output --partial "paused deliberately"
  assert_output --partial "edit action"
  refute_output --partial "staged tree at this stop is EMPTY"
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
  {
    printf '100644 %s 1\t%s\0' "$base_blob" unrelated.txt
    printf '100644 %s 2\t%s\0' "$base_blob" unrelated.txt
    printf '100644 %s 3\t%s\0' "$base_blob" unrelated.txt
  } > "$BATS_TEST_TMPDIR/matrix-packet"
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

@test "matrix/empty-pick: the keep guidance keeps an explicitly unsigned rebase unsigned" {
  # Value: protects=the empty-pick recovery's signing fallback — when the
  #   sequencer recorded no signing request (rebase started --no-gpg-sign),
  #   the suggested keep command must stay unsigned explicitly;
  #   fails_when=the fallback is dropped: with commit.gpgSign=true a bare
  #   `git commit --allow-empty -C REBASE_HEAD` inherits signing from
  #   config and exits 128 with a failing signer (reviewer-verified on
  #   Git 2.43 and 2.56);
  #   why_new=the fallback existed only on the recreated-merge form; the
  #   pick form's row asserted the bare command as the CORRECT output;
  #   seam=none; no_claim=does not exercise an actually signing signer.
  _fixture_one_file_conflict
  git config commit.gpgSign true
  git rebase --merge --empty=ask --no-gpg-sign main > /dev/null 2>&1 || true

  run hug rbc-other -f
  assert_failure
  assert_output --partial "git commit --allow-empty -C REBASE_HEAD --no-gpg-sign"

  # The documented command succeeds under the inherited signing config.
  git commit --allow-empty -C REBASE_HEAD --no-gpg-sign
  run hug rbc
  assert_success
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
  # Both pickers get the same refusal: the apply backend has no recorded
  # side stages, so rbc-other is refused exactly like rbc-current.
  run hug rbc-other -f
  assert_failure
  assert_output --partial "apply-backend"
  # The mail/apply state is untouched.
  [[ -d "$(git rev-parse --git-path rebase-apply)" ]]
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# Row: Standalone operations (cherry-pick / revert)
#
# A standalone operation conflict is NOT a rebase: both pickers refuse with
# the standalone diagnostic naming the operation, pointing at the matching
# Git command.
# -----------------------------------------------------------------------------

@test "matrix/standalone: a cherry-pick conflict refuses both pickers with the standalone diagnostic" {
  _fixture_std_history
  # Cherry-pick topic's first commit onto main: it changes first.txt, which
  # main also changed — a genuine standalone cherry-pick conflict.
  git checkout -q main
  run git cherry-pick "$(git rev-parse topic~1)"
  [[ "$status" -ne 0 ]]
  [[ -e "$(git rev-parse --git-path CHERRY_PICK_HEAD)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "first.txt" ]]

  run hug rbc-current -f
  assert_failure
  assert_output --partial "standalone 'cherry-pick'"
  run hug rbc-other -f
  assert_failure
  assert_output --partial "standalone 'cherry-pick'"

  # The pick state is untouched for manual resolution.
  [[ -e "$(git rev-parse --git-path CHERRY_PICK_HEAD)" ]]
  [[ -n "$(git ls-files -u -s -- first.txt)" ]]
  refute_output --partial "Resolving"
  refute_output --partial "Rebase complete"
  git cherry-pick --abort 2> /dev/null || true
}

@test "matrix/standalone: a merge conflict refuses both pickers with the standalone diagnostic" {
  _fixture_std_history
  # Merge topic's FIRST commit into main: first.txt diverged on both sides
  # (second.txt is not in topic~1, so the conflict is single-file) — a
  # genuine standalone merge conflict (MERGE_HEAD present, no rebase state).
  git checkout -q main
  run git merge --no-edit "$(git rev-parse topic~1)"
  [[ "$status" -ne 0 ]]
  [[ -e "$(git rev-parse --git-path MERGE_HEAD)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "first.txt" ]]

  run hug rbc-current -f
  assert_failure
  assert_output --partial "standalone 'merge'"
  run hug rbc-other -f
  assert_failure
  assert_output --partial "standalone 'merge'"

  # The merge state is untouched for manual resolution.
  [[ -e "$(git rev-parse --git-path MERGE_HEAD)" ]]
  [[ -n "$(git ls-files -u -s -- first.txt)" ]]
  refute_output --partial "Resolving"
  refute_output --partial "Rebase complete"
  git merge --abort 2> /dev/null || true
}

@test "rb: the staging hint resists hostile GIT pathspec environment settings" {
  # Value: protects=the full printed staging command (_rbc_stage_hint):
  #   the command-scoped GIT_*PATHSPECS pins AND the :(top,literal) magic;
  #   fails_when=the hint loses its pins: an ambient GIT_ICASE_PATHSPECS=1
  #   widens the literal match so a sibling-cased FiLe.txt decoy joins the
  #   staged set and rides the replayed commit, and GIT_LITERAL_PATHSPECS=1
  #   makes git read :(top,literal) as a filename (exit 128) — both
  #   reviewer-verified live on the shipped hint;
  #   why_new=the replaced row built a standalone merge but never ran the
  #   printed command, so the environment contract went unexercised;
  #   seam=none; no_claim=does not pin git's own env precedence rules.
  printf 'base\n' > file.txt
  git add file.txt && git commit -qm base
  git switch -qc topic
  printf 'topic\n' > file.txt && git commit -qam "topic file"
  git switch main
  printf 'main\n' > file.txt && git commit -qam "main file"
  printf 'decoy\n' > FiLe.txt
  git switch topic

  run hug rb main -f
  assert_failure
  assert_output --partial "hug a --"
  local matched emitted
  matched=$(grep -m1 "env -u GIT_LITERAL_PATHSPECS" <<< "$output")
  [[ -n "$matched" ]]
  # The logger decorates the line (level icon, indent); strip to the bare
  # command the user would select and paste.
  emitted="${matched#*env -u }"
  emitted="env -u $emitted"

  # The user pastes the printed command with the hostile environment still
  # exported in their shell.
  export GIT_ICASE_PATHSPECS=1
  bash -c "$emitted"
  # The staged set is the decisive assertion: exactly the conflicted file,
  # never the case-decoy.
  [[ "$(git diff --cached --name-only)" == "file.txt" ]]
  unset GIT_ICASE_PATHSPECS

  export GIT_LITERAL_PATHSPECS=1
  bash -c "$emitted"
  unset GIT_LITERAL_PATHSPECS
  [[ "$(git diff --cached --name-only)" == "file.txt" ]]
}

@test "matrix/standalone: a revert conflict refuses both pickers with the standalone diagnostic" {
  _fixture_std_history
  # Revert topic's first commit on main: the reverse patch (first.txt
  # topic-first -> base) does not apply onto main-first — a genuine
  # standalone revert conflict.
  git checkout -q main
  run git revert --no-edit "$(git rev-parse topic~1)"
  [[ "$status" -ne 0 ]]
  [[ -e "$(git rev-parse --git-path REVERT_HEAD)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "first.txt" ]]

  run hug rbc-current -f
  assert_failure
  assert_output --partial "standalone 'revert'"
  run hug rbc-other -f
  assert_failure
  assert_output --partial "standalone 'revert'"

  [[ -e "$(git rev-parse --git-path REVERT_HEAD)" ]]
  [[ -n "$(git ls-files -u -s -- first.txt)" ]]
  refute_output --partial "Rebase complete"
  git revert --abort 2> /dev/null || true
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

@test "matrix/recreated-merge: a manually committed merge gets plain-continue guidance on re-invocation" {
  # The empty-merge guidance keys off `action == merge` (it must survive
  # the kind downgrade after staging) — but if the user already committed
  # the merge MANUALLY between invocations, MERGE_HEAD is consumed and the
  # both-parents keep command would create a SECOND empty commit. A
  # re-invocation must detect the consumed marker and hand over to plain
  # continuation instead.
  _fixture_recreated_merge

  run hug rbc-other -f
  assert_failure
  assert_output --partial "preserve BOTH parents"

  # The user runs the documented keep command (consumes MERGE_HEAD); the
  # sequencer stays paused afterwards.
  GIT_EDITOR=true git commit --allow-empty --edit -C REBASE_HEAD
  [[ ! -e "$(git rev-parse --git-path MERGE_HEAD)" ]]
  [[ -d "$(git rev-parse --git-path rebase-merge)" ]]

  run hug rbc-other -f
  assert_failure
  refute_output --partial "preserve BOTH parents"
  refute_output --partial "--allow-empty"
  assert_output --partial "hug rbc"
  refute_output --partial "Rebase complete"
  # The sequencer state is untouched — 'hug rbc' is the user's next step.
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
  assert_output --partial "the same index stage"       # --all repeats an index stage
  assert_output --partial "Preview the CURRENT stop"   # --dry-run is a current-stop preview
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
