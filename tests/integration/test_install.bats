#!/usr/bin/env bats
# Tests for install.sh's dependency guard.
#
# WHY THIS FILE: install.sh used to refuse every checkout without uv on PATH,
# although `git-hughelp` runs a pre-built sibling venv without ever calling uv
# (an image can build it at image time). The guard now accepts that venv in
# uv's place. Each test runs the REAL installer against a throwaway tree with
# a throwaway HOME, so nothing touches the developer's shell rc files.
#
# LESSON: `env -i` is what makes these hermetic. Without it an inherited
# HUG_SKIP_UV_CHECK, an inherited uv on PATH, or the developer's real HOME
# would silently decide the outcome instead of the fixture.

load ../test_helper

setup() {
  # Precondition for the whole file: uv ABSENT from the installer's PATH
  # (/usr/bin:/bin, see _run_installer). A distro-packaged /usr/bin/uv would
  # let the guard pass through uv, and the "neither uv nor a sibling venv"
  # arm would then wrongly demand a failure. Skipping beats asserting
  # something the host cannot set up.
  if env PATH=/usr/bin:/bin bash -c 'command -v uv' > /dev/null 2>&1; then
    skip "uv is installed under /usr/bin or /bin, so the installer cannot run without it"
  fi
  TEST_TEMP_DIR=$(create_temp_repo_dir)
  mkdir -p "$TEST_TEMP_DIR/home" "$TEST_TEMP_DIR/tree"
  cp "$PROJECT_ROOT/install.sh" "$TEST_TEMP_DIR/tree/install.sh"
}

teardown() {
  rm -rf "$TEST_TEMP_DIR"
}

# Nothing inherited: no HUG_SKIP_UV_CHECK, no uv, no HUG_HOME. Extra NAME=value
# assignments pass through to the installer.
_run_installer() {
  env -i HOME="$TEST_TEMP_DIR/home" PATH=/usr/bin:/bin "$@" bash "$TEST_TEMP_DIR/tree/install.sh"
}

_ship_sibling_venv() {
  local python="$TEST_TEMP_DIR/tree/git-config/lib/python/.venv/bin/python"
  mkdir -p "$(dirname "$python")"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$python"
  chmod +x "$python"
}

@test "installer refuses a checkout with neither uv nor a sibling venv" {
  run --separate-stderr _run_installer
  assert_failure 1
  assert_stderr --partial "uv is required by Hug SCM"
  refute_output --partial "Hug has been installed."
}

# Value: protects=a checkout that ships git-config/lib/python/.venv installs without uv, which git-hughelp never invokes when that venv is complete; fails_when=the guard goes back to demanding uv unconditionally; why_new=no test covered the installer's dependency guard; seam=none; no_claim=that the shipped venv is complete (a stub interpreter stands in; git-hughelp checks the search extra itself)
@test "installer accepts a checkout that ships a sibling venv instead of uv" {
  _ship_sibling_venv
  run --separate-stderr _run_installer
  assert_success
  assert_output --partial "Hug has been installed."
  refute_stderr --partial "uv is required"
}

@test "HUG_SKIP_UV_CHECK=1 still bypasses the guard" {
  run --separate-stderr _run_installer HUG_SKIP_UV_CHECK=1
  assert_success
  assert_output --partial "Hug has been installed."
}
