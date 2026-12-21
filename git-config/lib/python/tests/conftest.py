"""
Pytest configuration and shared fixtures for Hug SCM Python helpers.

This module provides common test fixtures and configuration following
Google's Python testing best practices.
"""

# WHY: the help_search_cache guard below installs its two wrappers INTO the
# help_search namespace, and test_help_search's lazy-annotations test requires
# every annotation it finds there to still be a string (pyproject promises
# Python 3.9, which rejects PEP 604 unions evaluated at import). Without this
# line the wrappers would carry evaluated annotations into that namespace and
# fail that test — correctly.
from __future__ import annotations

import os
import sys
from pathlib import Path

import pytest

# Import command mock framework from installed library
# These must be imported before pytest due to E402 rules
from command_mock.player import CommandMockPlayer
from command_mock.recorder import CommandMockRecorder

# Add parent directory to Python path for module imports
PYTHON_LIB_DIR = Path(__file__).parent.parent
sys.path.insert(0, str(PYTHON_LIB_DIR))


@pytest.fixture(scope="session", autouse=True)
def ensure_hug_home():
    """Set HUG_HOME for subprocess --help invocations during metadata collection."""
    if not os.environ.get("HUG_HOME"):
        # Walk up from conftest.py location to find repo root (.git marker)
        candidate = Path(__file__).resolve().parent
        while candidate != candidate.parent:
            if (candidate / ".git").exists():
                os.environ["HUG_HOME"] = str(candidate)
                return
            candidate = candidate.parent


@pytest.fixture(autouse=True)
def help_search_cache(tmp_path, monkeypatch) -> Path:
    """Stand-in for help_search's default cache directory (`/tmp/cache/hug`).

    WHY: `collect_metadata` saves whenever it queried a script — even with
    use_cache=False, which only skips the READ — and its default `cache_dir`
    is the real, machine-wide cache that every `hug help /` and every card
    hint reads. Any in-process call that omits `cache_dir` therefore used to
    overwrite the developer's cache (observed: 98 real entries replaced by one
    `git-a` fixture row), and a warm real cache could hand one test rows that
    another run had written.

    HOW: a default argument value is bound when its function is defined, so
    patching `help_search._DEFAULT_CACHE_DIR` alone would not move the
    default. The two disk functions are the choke point every caller goes
    through — `collect_metadata`'s save, `main()`'s argparse default,
    `render_card`'s peek — so a path in the default directory is redirected
    there, per test. A test that names its own `cache_dir` (outside that
    directory) keeps full control of its file.

    COST: an in-process `main()` call that names neither --bin-dir nor
    --cache-dir collects cold, because help_search collects for every mode
    before it branches and the stand-in starts empty. Such a call used to
    read the real cache, whose rows at that point were whatever earlier
    tests had written there — fixture rows, as often as not. CI never had a
    warm cache either, so this only makes a local run match CI: the full
    Python suite measures the same with and without this guard.

    Returns the stand-in directory, for tests that assert where a write landed.
    """
    import help_search

    default_dir = Path(help_search._DEFAULT_CACHE_DIR)
    stand_in = tmp_path / "help-search-cache"
    real_load, real_save = help_search._load_cache, help_search._save_cache

    def stand_in_for(cache_file: Path) -> Path:
        cache_file = Path(cache_file)
        if cache_file.parent == default_dir:
            return stand_in / cache_file.name
        return cache_file

    def load_from_stand_in(cache_file: Path) -> dict:
        return real_load(stand_in_for(cache_file))

    def save_to_stand_in(cache_file: Path, data: dict) -> None:
        real_save(stand_in_for(cache_file), data)

    monkeypatch.setattr(help_search, "_load_cache", load_from_stand_in)
    monkeypatch.setattr(help_search, "_save_cache", save_to_stand_in)
    return stand_in


def pytest_addoption(parser):
    """Add custom command line options."""
    parser.addoption(
        "--regenerate-mocks",
        action="store_true",
        default=False,
        help="Regenerate mock data from real command calls",
    )
    parser.addoption(
        "--command-type",
        default="git",
        help="Command type for mocks (default: git). Examples: git, docker, npm",
    )


@pytest.fixture(scope="session")
def command_type(request):
    """Get command type from CLI or test parameter."""
    try:
        return request.config.getoption("--command-type")
    except ValueError:
        # Default to git when option not provided
        return "git"


@pytest.fixture(scope="session")
def regenerate_mocks(request):
    """Session-scoped fixture indicating if mocks should be regenerated."""
    try:
        return request.config.getoption("--regenerate-mocks")
    except ValueError:
        return False


@pytest.fixture
def command_mock(command_type, regenerate_mocks):
    """
    Fixture providing command mock player or recorder.

    Returns CommandMockRecorder if --regenerate-mocks is set,
    otherwise CommandMockPlayer.

    Points to LOCAL fixtures directory in this project, allowing hug-scm
    to maintain its own test data while using the framework library.
    """
    # CRITICAL: Point to LOCAL fixtures directory with hug-scm-specific mocks
    local_fixtures_root = Path(__file__).parent / "fixtures"

    if regenerate_mocks:
        return CommandMockRecorder(command_type, fixtures_root=local_fixtures_root)
    else:
        return CommandMockPlayer(command_type, fixtures_root=local_fixtures_root)


@pytest.fixture
def sample_git_log_co_changes():
    """
    Sample git log output for co-changes analysis.

    Format: commit hash followed by file names.
    """
    return """abc1234567890123456789012345678901234567
file_a.py
file_b.py

def4567890123456789012345678901234567890
file_a.py
file_c.py

1234567890abcdef1234567890abcdef12345678
file_a.py
file_b.py
file_c.py

fedcba0987654321fedcba0987654321fedcba09
file_b.py
file_c.py

00112233445566778899aabbccddeeff00112233
file_a.py
file_b.py
"""


@pytest.fixture
def sample_git_log_activity():
    """
    Sample git log output for activity analysis.

    Format: timestamp|author
    """
    return """2024-11-17 09:30:15 -0500|Alice Smith
2024-11-17 10:45:22 -0500|Bob Johnson
2024-11-17 14:15:33 -0500|Alice Smith
2024-11-16 09:20:11 -0500|Charlie Brown
2024-11-16 15:30:45 -0500|Bob Johnson
2024-11-15 22:15:30 -0500|Alice Smith
2024-11-15 02:30:15 -0500|Bob Johnson
2024-11-13 10:00:00 -0500|Alice Smith
"""


@pytest.fixture
def sample_git_log_ownership_file():
    """
    Sample git log output for file ownership analysis.

    Format: hash|author|date
    """
    return """abc1234|Alice Smith|2024-11-17 09:30:15 -0500
def5678|Bob Johnson|2024-11-10 14:20:30 -0500
ghi9012|Alice Smith|2024-11-09 11:15:45 -0500
jkl3456|Alice Smith|2024-11-01 16:30:22 -0500
mno7890|Charlie Brown|2024-10-15 09:45:10 -0500
pqr1234|Bob Johnson|2024-09-20 13:20:15 -0500
stu5678|Alice Smith|2024-08-10 10:30:45 -0500
"""


@pytest.fixture
def sample_git_log_ownership_author():
    """
    Sample git log output for author expertise analysis.

    Format: hash followed by file names, for specific author.
    """
    return """abc1234567890123456789012345678901234567
src/auth/login.py
src/auth/session.py

def4567890123456789012345678901234567890
src/auth/login.py
tests/auth/test_login.py

ghi7890123456789012345678901234567890123
src/api/users.py
src/models/user.py

jkl0123456789012345678901234567890123456
src/auth/session.py
src/auth/middleware.py
"""


@pytest.fixture
def mock_git_log_minimal():
    """Minimal git log output for edge case testing."""
    return """abc1234567890123456789012345678901234567
single_file.py
"""


@pytest.fixture
def empty_git_log():
    """Empty git log output for error case testing."""
    return ""
