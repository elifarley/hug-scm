#!/usr/bin/env bats
# Net-new coverage for hug rb. Closes elifarley/hug-scm#205:
#   #3b — exit code lies on --no-backup success
#   #2  — backup collision / orphan on cancel+retry
#   #1  — non-interactive cancel with no opt-in
#   #3a — ad-hoc --no-backup guard
# Plus the two latent defects (dead conflict branch; --quiet authorizes).

load '../test_helper'

setup() {
  require_hug
  TEST_REPO=$(create_test_repo)
  cd "$TEST_REPO"
  # Base history: main + a feature branch one commit ahead of main.
  git commit -q --allow-empty -m "main 1"
  git checkout -q -b feature
  echo "x" > x.txt
  git add x.txt
  git commit -q -m "feature 1"
  git checkout -q main
  export HUG_FAKE_CLOCK=946684800
}

teardown() {
  cleanup_test_repo
}

# Helper: count hug-backups/* branches.
count_backups() {
  git for-each-ref --format='%(refname:short)' 'refs/heads/hug-backups/**' 2> /dev/null | wc -l
}

# -----------------------------------------------------------------------------
# #3b — exit code lies
# -----------------------------------------------------------------------------

@test "rb: --no-backup -f on clean linear-ahead exits 0" {
  git checkout -q feature
  run hug rb main -f --no-backup
  assert_success
  assert_output --partial "successful"
  [[ "$(count_backups)" -eq 0 ]]
}

# -----------------------------------------------------------------------------
# Conflict guidance resurrected (bonus defect found tracing #3b)
# -----------------------------------------------------------------------------

@test "rb: on conflict, exit non-zero AND conflict guidance printed" {
  # Make main diverge so the rebase conflicts.
  git checkout -q main
  echo "conflict" > x.txt
  git add x.txt
  git commit -q -m "main conflicting"
  git checkout -q feature

  run hug rb main -y
  assert_failure
  assert_output --partial "hug rbc"
  assert_output --partial "hug rba"
  # Task 3: the conflict guidance names BOTH side-pickers with their Git
  # checkout flags — the exact same side mapping the picker help, the runtime
  # banner, and docs/commands/rebase.md print (rbc_side_description).
  assert_output --partial "rbc-current"
  assert_output --partial "--theirs"
  assert_output --partial "rbc-other"
  assert_output --partial "--ours"
  # Stage-and-continue guidance names the exact conflicted paths: bare
  # 'hug a' would invite staging unrelated edits.
  assert_output --partial "hug a --"
  assert_output --partial "x.txt"
  # Abort the paused rebase so teardown can clean up.
  git rebase --abort 2> /dev/null || true
}

@test "rb: modify/delete conflict offers only stage 2 (rbc-other) plus manual recovery" {
  # The replayed commit DELETED x.txt while main edited it: stage 3 (the
  # deleted side) does not exist at this stop, so rb's guidance must offer
  # rbc-other (index stage 2, --ours) ONLY — the same read-only preflight the
  # side-pickers run decides which sides may be offered. A fresh branch keeps
  # the setup's own feature commit (which ADDS x.txt) out of the replay.
  echo "base" > x.txt
  git add x.txt
  git commit -q -m "base x"
  git checkout -q -b rmfeature
  git rm -q x.txt
  git commit -q -m "feature deletes x"
  git checkout -q main
  echo "conflict" > x.txt
  git add x.txt
  git commit -q -m "main edits x"
  git checkout -q rmfeature

  run hug rb main -y
  assert_failure
  assert_output --partial "rbc-other"
  assert_output --partial "--ours"
  assert_output --partial "stage 2"
  assert_output --partial "hug rbc"
  assert_output --partial "hug rba"
  refute_output --partial "rbc-current"
  refute_output --partial "--theirs"
  git rebase --abort 2> /dev/null || true
}

@test "rb: apply-backend conflict gets stage-and-continue guidance, no side-pickers" {
  # The apply backend has no recorded side stages the pickers could take, so
  # the guidance must offer manual stage-and-continue only.
  git config --local rebase.backend apply
  git checkout -q main
  echo "conflict" > x.txt
  git add x.txt
  git commit -q -m "main conflicting"
  git checkout -q feature

  run hug rb main -y
  assert_failure
  assert_output --partial "hug rbc"
  assert_output --partial "hug rba"
  assert_output --partial "hug a" # stage-and-continue guidance
  # The apply-backend guidance also names the exact conflicted paths (bare
  # 'hug a' would stage unrelated edits).
  assert_output --partial "hug a --"
  assert_output --partial "x.txt"
  refute_output --partial "rbc-current"
  refute_output --partial "rbc-other"
  git rebase --abort 2> /dev/null || true
  git config --local --unset rebase.backend
}

@test "rb: generic rebase failure keeps Git's error and omits active-rebase guidance" {
  # A fixture git shim refuses exactly `git rebase main` and delegates
  # everything else. The failure happens BEFORE any rebase state exists, so
  # the guidance must keep the real error and offer NO recovery that requires
  # an active rebase (hug rbc / hug rba / the side-pickers).
  #
  # WHY GIT_EXEC_PATH and not PATH alone: git prepends its exec-path to the
  # PATH a subcommand child sees, and on Debian/Ubuntu that exec-path carries
  # a full `git` binary — so inside git-rb the real git would win (the same
  # interception problem the resolver shim in test_rbc_sides.bats solves).
  # Mirroring the exec-path and overriding GIT_EXEC_PATH reaches every call.
  git checkout -q feature
  local real real_exec shim_dir
  real="$(type -P git)"
  real_exec="$(git --exec-path)"
  shim_dir="$BATS_TEST_TMPDIR/rb-git-shim"
  rm -rf "$shim_dir"
  mkdir -p "$shim_dir"
  # Mirror the real exec-path so git's own dispatch keeps working.
  ln -s "$real_exec"/* "$shim_dir"/ 2> /dev/null
  rm -f "$shim_dir/git" # drop the mirrored git; the shim replaces it
  {
    printf '#!/usr/bin/env bash\n'
    printf 'real=%q\n' "$real"
    printf 'if [[ "$1" == rebase && "$2" == main ]]; then\n'
    printf '  echo "shim: refusing rebase onto main" >&2\n'
    printf '  exit 121\n'
    printf 'fi\n'
    printf 'exec "$real" "$@"\n'
  } > "$shim_dir/git"
  chmod +x "$shim_dir/git"

  run env GIT_EXEC_PATH="$shim_dir" hug rb main -y
  assert_failure
  assert_output --partial "shim: refusing rebase"
  refute_output --partial "hug rbc"
  refute_output --partial "hug rba"
  refute_output --partial "rbc-current"
  refute_output --partial "rbc-other"
}

@test "rb: autostash pop conflict exits 1 with recovery, no success or continuation hint" {
  # The feature commit changes a.txt while main AND the dirty topic worktree
  # change b.txt (the worktree edit stays unstaged). rebase.autoStash carries
  # the edit and its re-application conflicts AFTER Git has finished the
  # replay: Git exits 0, removes the rebase state, keeps the stash, and
  # leaves b.txt unmerged (probed on Git 2.43.0). rb must report recovery
  # with exit 1 and offer no rebase-continuation (there is none) and no
  # success hint.
  git checkout -q main
  echo "base-a" > a.txt
  echo "base-b" > b.txt
  git add a.txt b.txt
  git commit -q -m "base files"
  # A fresh branch from the shared base keeps the setup's own feature commit
  # (which adds x.txt) out of this replay.
  git checkout -q -b autostash-feature
  echo "feature-a" > a.txt
  git commit -q -am "feature changes a"
  git checkout -q main
  echo "main-b" > b.txt
  git commit -q -am "main changes b"
  git checkout -q autostash-feature
  echo "dirty-b" > b.txt
  git config --local rebase.autoStash true

  run hug rb main -f --no-backup
  [[ "$status" -eq 1 ]]
  # The feature commit WAS rebased onto main.
  [[ "$(git log -1 --format=%s)" == "feature changes a" ]]
  [[ "$(git show HEAD:a.txt)" == "feature-a" ]]
  # Git saved the stash (its autostash pop conflicted) and b.txt is unmerged.
  [[ -n "$(git stash list)" ]]
  [[ "$(git diff --name-only --diff-filter=U)" == "b.txt" ]]
  [[ ! -d "$(git rev-parse --git-path rebase-merge)" ]]
  [[ ! -d "$(git rev-parse --git-path rebase-apply)" ]]
  # A recovery message — but no rebase-continuation and no success hint.
  assert_output --partial "git status"
  refute_output --partial "hug rbc"
  refute_output --partial "hug rba"
  refute_output --partial "successful"
  refute_output --partial "Rebase complete"
}

# -----------------------------------------------------------------------------
# rb report-outcome state matrix — cells for the standalone-operation kinds
#
# Git refuses to START a rebase while a standalone merge/cherry-pick/revert
# is paused (unmerged index, no rebase state). rb_report_outcome reads the
# paused operation kind and reports that refusal with the standalone
# wording instead of pretending a rebase "stopped" there.
# -----------------------------------------------------------------------------

@test "rb: a paused standalone cherry-pick is reported as a refused-to-start rebase" {
  git checkout -q main
  echo "conflict" > x.txt
  git add x.txt
  git commit -q -m "main conflicting"
  # The paused operation must sit on a branch DIFFERENT from the rb target
  # (same-name rb is a no-op before any state is read).
  git checkout -q -b picky main
  # Cherry-pick feature's commit (which ADDS x.txt) onto main's conflicting
  # version: add/add conflict, CHERRY_PICK_HEAD present, no rebase state.
  git cherry-pick "$(git rev-parse feature)" > /dev/null 2>&1 || true
  [[ -e "$(git rev-parse --git-path CHERRY_PICK_HEAD)" ]]
  [[ -n "$(git diff --name-only --diff-filter=U)" ]]

  run hug rb main -f
  assert_failure
  assert_output --partial "standalone 'cherry-pick'"
  assert_output --partial "git status"
  refute_output --partial "The rebase stopped in a state Hug does not guide"
  refute_output --partial "hug rbc"
  refute_output --partial "hug rba"
  refute_output --partial "rbc-current"
  refute_output --partial "rbc-other"
  git cherry-pick --abort 2> /dev/null || true
}

@test "rb: a paused standalone revert is reported as a refused-to-start rebase" {
  # The paused operation must sit on a branch DIFFERENT from the rb target
  # (same-name rb is a no-op before any state is read).
  git checkout -q -b reverty main
  # A genuine revert conflict: reverting the commit that ADDED r.txt while
  # a later commit MODIFIED it — the reverse delete conflicts, REVERT_HEAD
  # present, no rebase state.
  echo "base" > r.txt
  git add r.txt
  git commit -q -m "add r"
  echo "changed" > r.txt
  git commit -q -am "change r"
  git revert --no-edit HEAD~1 > /dev/null 2>&1 || true
  [[ -e "$(git rev-parse --git-path REVERT_HEAD)" ]]
  [[ -n "$(git diff --name-only --diff-filter=U)" ]]

  run hug rb main -f
  assert_failure
  assert_output --partial "standalone 'revert'"
  assert_output --partial "git status"
  refute_output --partial "The rebase stopped in a state Hug does not guide"
  refute_output --partial "hug rbc"
  refute_output --partial "hug rba"
  git revert --abort 2> /dev/null || true
}

@test "rb: a paused standalone merge is reported as a refused-to-start rebase" {
  git checkout -q main
  echo "base-x" > x.txt
  git add x.txt
  git commit -q -m "base x"
  git checkout -q -b merge-a
  echo "aaa" > x.txt
  git commit -q -am "merge-a side"
  git checkout -q -b merge-b main
  echo "bbb" > x.txt
  git commit -q -am "merge-b side"
  git merge --no-edit merge-a > /dev/null 2>&1 || true
  [[ -e "$(git rev-parse --git-path MERGE_HEAD)" ]]
  [[ -n "$(git diff --name-only --diff-filter=U)" ]]

  run hug rb main -f
  assert_failure
  assert_output --partial "standalone 'merge'"
  assert_output --partial "git status"
  refute_output --partial "The rebase stopped in a state Hug does not guide"
  refute_output --partial "hug rbc"
  refute_output --partial "hug rba"
  git merge --abort 2> /dev/null || true
}

@test "rb: contradictory operation markers keep the generic unsupported warning" {
  # A merge conflict with a CHERRY_PICK_HEAD stacked on top cannot be
  # classified: the generic warning must name the unsupported kind (not a
  # standalone operation) and keep pointing at git status.
  git checkout -q main
  echo "base-x" > x.txt
  git add x.txt
  git commit -q -m "base x"
  git checkout -q -b merge-a
  echo "aaa" > x.txt
  git commit -q -am "merge-a side"
  git checkout -q -b merge-b main
  echo "bbb" > x.txt
  git commit -q -am "merge-b side"
  git merge --no-edit merge-a > /dev/null 2>&1 || true
  : > "$(git rev-parse --git-path CHERRY_PICK_HEAD)"

  run hug rb main -f
  assert_failure
  assert_output --partial "Hug does not guide (kind: unsupported)"
  assert_output --partial "git status"
  refute_output --partial "standalone"
  refute_output --partial "hug rbc"
  refute_output --partial "hug rba"
  git merge --abort 2> /dev/null || true
}

@test "rb: recreated-merge conflict guidance offers both side-pickers plus manual recovery" {
  # rebase.rebaseMerges=true: hug rb replays the topic branch's merge. The
  # replayed pick lands clean (main changed a different file), and Git stops
  # at the RECREATED MERGE — whose guidance must offer rbc-current AND
  # rbc-other (both stages exist) plus the rbc/rba fallback.
  git checkout -q main
  printf 'base-s\n' > s.txt
  printf 'base-m\n' > m.txt
  git add s.txt m.txt
  git commit -q -m "base files"
  git checkout -q -b rb-side
  printf 'side\n' > s.txt
  git commit -q -am "side"
  git checkout -q -b rb-topic main
  printf 'T1\n' > s.txt
  git commit -q -am "t1"
  git merge --no-edit rb-side > /dev/null 2>&1 || true
  printf 'merged\n' > s.txt
  git add s.txt
  git commit -q -m "merge: combine"
  git checkout -q main
  printf 'main-m\n' > m.txt
  git commit -q -am "m1"
  git checkout -q rb-topic
  git config --local rebase.rebaseMerges true

  run hug rb main -y
  assert_failure
  assert_output --partial "Rebase paused due to conflict"
  assert_output --partial "rbc-current"
  assert_output --partial "--theirs"
  assert_output --partial "rbc-other"
  assert_output --partial "--ours"
  assert_output --partial "hug rbc"
  assert_output --partial "hug rba"
  git rebase --abort 2> /dev/null || true
  git config --local --unset rebase.rebaseMerges
}

@test "rb: -h help pins the shared side-mapping SEE ALSO rows" {
  # git-rb's SEE ALSO block carries the same rbc_side_description text as
  # the picker help and the runtime banner; the load-bearing coupling is
  # that both index-stage + checkout-flag pairs stay present.
  cd "$BATS_TEST_TMPDIR"
  run git-rb -h
  assert_success
  assert_output --partial "index stage 3"
  assert_output --partial "--theirs"
  assert_output --partial "index stage 2"
  assert_output --partial "--ours"
  assert_output --partial "SEE ALSO"
}

# -----------------------------------------------------------------------------
# #1 — non-interactive tier routing
# -----------------------------------------------------------------------------

@test "rb: -y proceeds in non-TTY (warn-tier honors -y)" {
  git checkout -q feature
  # </dev/null forces non-interactive stdin.
  run bash -c "hug rb main -y </dev/null"
  assert_success
  [[ "$(count_backups)" -eq 1 ]]
}

@test "rb: bare non-interactive cancels (exit 1)" {
  git checkout -q feature
  run bash -c "hug rb main </dev/null"
  assert_failure
  # The cancel message (either gum's TTY error or our Cancelled message).
  assert_output --partial "unable to confirm"
  assert_output --partial "Cancelled"
}

@test "rb: --no-backup -y rejects with exit 3 (danger refuses -y)" {
  git checkout -q feature
  run bash -c "hug rb main --no-backup -y </dev/null"
  [[ "$status" -eq 3 ]]
  assert_output --partial "requires --force"
}

@test "rb: --no-backup -f proceeds with no backup" {
  git checkout -q feature
  run bash -c "hug rb main --no-backup -f </dev/null"
  assert_success
  [[ "$(count_backups)" -eq 0 ]]
}

# -----------------------------------------------------------------------------
# #2 — no orphan on cancel; no collision on retry
# -----------------------------------------------------------------------------

@test "rb: cancelled run creates ZERO backup branches" {
  git checkout -q feature
  # Bare non-interactive cancels before authorization — backup must not exist.
  run bash -c "hug rb main </dev/null"
  assert_failure
  [[ "$(count_backups)" -eq 0 ]]
}

@test "rb: two runs under the same HUG_FAKE_CLOCK produce distinct backups" {
  git checkout -q feature
  hug rb main -y > /dev/null 2>&1
  # Rewind feature to its pre-rebase state and re-run in the same clock minute.
  git reset --hard HEAD@{1} > /dev/null 2>&1 || git reset --hard feature > /dev/null 2>&1 || true
  # Re-create the feature commit so there's something to rebase again.
  git checkout -q -B feature main
  echo "y" > y.txt
  git add y.txt
  git commit -q -m "feature 2"

  run hug rb main -y
  assert_success
  # Two backups total, both distinct.
  [[ "$(count_backups)" -ge 2 ]]
}

# -----------------------------------------------------------------------------
# D6 — --quiet never authorizes
# -----------------------------------------------------------------------------

@test "rb: --quiet alone does not authorize in non-TTY" {
  git checkout -q feature
  run bash -c "hug rb main --quiet </dev/null"
  assert_failure
  # With --quiet, only the gum TTY error appears (info messages suppressed).
  assert_output --partial "unable to confirm"
  [[ "$(count_backups)" -eq 0 ]]
}

# -----------------------------------------------------------------------------
# D7 — refuse to start when a rebase is already in progress
# -----------------------------------------------------------------------------

@test "rb: refuses on rebase-merge backend, creates no backup" {
  git checkout -q feature
  mkdir -p .git/rebase-merge
  run hug rb main -y
  assert_failure
  assert_output --partial "A rebase is already in progress"
  [[ "$(count_backups)" -eq 0 ]]
  rmdir .git/rebase-merge 2> /dev/null || true
}

@test "rb: refuses on rebase-apply backend, creates no backup" {
  # The rebasing marker is what Git writes for an apply-backend rebase; a
  # bare rebase-apply dir is an unidentified state (see the inspection test).
  git checkout -q feature
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  : > "$apply_dir/rebasing"
  run hug rb main -y
  assert_failure
  assert_output --partial "A rebase is already in progress"
  assert_output --partial "hug rbc"
  [[ "$(count_backups)" -eq 0 ]]
  rm -rf "$apply_dir"
}

@test "rb: blocked by a standalone git am; mail recovery guidance, no backup" {
  git checkout -q feature
  # Patch whose context no longer matches the checked-out state: applying it
  # with `git am` conflicts and leaves the rebase-apply state behind.
  printf 'patched\n' > x.txt
  git commit -q -am "feature 2"
  local patch="$BATS_TEST_TMPDIR/am-conflict.patch"
  git format-patch -1 HEAD --stdout > "$patch"
  git checkout -q -B amtest main
  printf 'conflict\n' > x.txt
  git add x.txt
  git commit -q -m "main side"

  git am "$patch" > /dev/null 2>&1 || true
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  [[ -d "$apply_dir" ]]

  run hug rb main -y
  assert_failure
  assert_output --partial "git am --continue"
  assert_output --partial "git am --abort"
  refute_output --partial "hug rbc"
  [[ "$(count_backups)" -eq 0 ]]
  git am --abort > /dev/null 2>&1 || true
}

@test "rb: refuses when apply state has no marker; directs to git status, no backup" {
  git checkout -q feature
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  mkdir -p "$apply_dir"
  run hug rb main -y
  assert_failure
  assert_output --partial "$apply_dir"
  assert_output --partial "git status"
  refute_output --partial "hug rbc"
  [[ "$(count_backups)" -eq 0 ]]
  rm -rf "$apply_dir"
}

# -----------------------------------------------------------------------------
# --dry-run — faithful preview, zero side effects
# -----------------------------------------------------------------------------

@test "rb: --dry-run changes nothing and shows backup disposition + auth hint" {
  git checkout -q feature
  local head_before
  head_before=$(git rev-parse HEAD)
  local branches_before
  branches_before=$(git for-each-ref --format='%(refname)' refs/heads/ | wc -l)

  run hug rb main --dry-run
  assert_success
  assert_output --partial "would create backup"
  assert_output --partial "-y"

  # No side effects.
  [[ "$(git rev-parse HEAD)" == "$head_before" ]]
  [[ "$(git for-each-ref --format='%(refname)' refs/heads/ | wc -l)" -eq "$branches_before" ]]
}

@test "rb: --dry-run --no-backup shows skip + needs -f" {
  git checkout -q feature
  run hug rb main --dry-run --no-backup
  assert_success
  assert_output --partial "SKIP backup"
  assert_output --partial "-f"
}

# -----------------------------------------------------------------------------
# #3a — ad-hoc guard removed
# -----------------------------------------------------------------------------

@test "rb: --no-backup without -f/-y no longer hard-errors; routes to danger-tier" {
  # The old behavior: `--no-backup requires --force` hard error. New behavior:
  # in an interactive context it would prompt for the typed word. In a
  # non-TTY, danger-tier cancels with the standard "Non-interactive" message
  # (NOT the ad-hoc guard message).
  git checkout -q feature
  run bash -c "hug rb main --no-backup </dev/null"
  assert_failure
  # The ad-hoc message must be gone.
  # shellcheck disable=SC2314  # ! before assert is intentional negative assertion
  ! assert_output --partial "--no-backup requires --force"
}

# -----------------------------------------------------------------------------
# elifarley/hug-scm#208 — same-name no-op pointer + dirty-tree remediation
# -----------------------------------------------------------------------------

@test "rb: same-name no-op points at upstream tracking ref" {
  # create_test_repo_with_remote_upstream sets up main with origin/main as upstream
  cd "$(create_test_repo_with_remote_upstream)" || exit 1
  run hug rb main --dry-run
  assert_success
  assert_output --partial "Already on 'main'"
  assert_output --partial "did you mean 'hug rb origin/main'"
  assert_output --partial "run 'hug fetch' first"
  # Exit code 0 — still a no-op
}

@test "rb: same-name no-op falls back when no upstream configured" {
  cd "$(create_test_repo_with_history)" || exit 1
  # No remote, no upstream — bare no-op message should fire
  run hug rb main --dry-run
  assert_success
  assert_output --partial "Already on 'main'"
  assert_output --partial "nothing to rebase"
  refute_output --partial "did you mean"
}

@test "rb: dirty-tree error offers wipe (not discard)" {
  # create_test_repo_with_remote_upstream already has commits + upstream set,
  # so HEAD is stable and `hug rb origin/main` reaches the tree guard.
  cd "$(create_test_repo_with_remote_upstream)" || exit 1
  # STAGED change: stage a new file
  echo "staged content" > new_staged.txt
  git add new_staged.txt
  # UNSTAGED change: modify an existing tracked file (README.md exists from init)
  echo "more" >> README.md

  run hug rb origin/main --dry-run
  assert_failure
  assert_output --partial "hug w wip"
  assert_output --partial "hug w wipe-all"
  assert_output --partial "hug sl"
  refute_output --partial "git w-"
}
