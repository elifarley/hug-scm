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
  git for-each-ref --format='%(refname:short)' 'refs/heads/hug-backups/**' 2>/dev/null | wc -l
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
  # Abort the paused rebase so teardown can clean up.
  git rebase --abort 2>/dev/null || true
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
  hug rb main -y >/dev/null 2>&1
  # Rewind feature to its pre-rebase state and re-run in the same clock minute.
  git reset --hard HEAD@{1} >/dev/null 2>&1 || git reset --hard feature >/dev/null 2>&1 || true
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
  rmdir .git/rebase-merge 2>/dev/null || true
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

  git am "$patch" >/dev/null 2>&1 || true
  local apply_dir
  apply_dir=$(git rev-parse --git-path rebase-apply)
  [[ -d "$apply_dir" ]]

  run hug rb main -y
  assert_failure
  assert_output --partial "git am --continue"
  assert_output --partial "git am --abort"
  refute_output --partial "hug rbc"
  [[ "$(count_backups)" -eq 0 ]]
  git am --abort >/dev/null 2>&1 || true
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
