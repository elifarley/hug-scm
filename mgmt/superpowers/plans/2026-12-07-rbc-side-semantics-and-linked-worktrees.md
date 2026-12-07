# Rebase Conflict Sides and Linked Worktrees Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `hug rbc-current` and `hug rbc-other` pick the documented side and report the actual result in primary and linked worktrees.

**Architecture:** Keep both CLI commands as thin callers of one resolver. Share read-only worktree state detection with `hug rb`. At each supported stop, check out the selected side, stage its captured index entries, and continue only under the verified sequencer state.

**Tech Stack:** Bash, Git sequencer and index commands, BATS, GNU Make, and VitePress Markdown.

**Design:** [Reviewed spec](../specs/2026-12-07-rbc-side-semantics-and-linked-worktrees-design.md) · [Approved intent](../intents/2026-12-07-rbc-side-semantics-and-linked-worktrees-intent.md) · [elifarley/hug-scm#362](https://github.com/elifarley/hug-scm/issues/362)

## Global constraints

- Keep `rbc-current` on stage 3 (`--theirs`) and `rbc-other` on stage 2 (`--ours`). In ordinary replay, stage 3 is the replayed commit and stage 2 is the rebased history so far. In a recreated merge, stage 3 is the side being merged and stage 2 is the current rebased `HEAD` side.
- Operate on the entire invoking worktree, even from a subdirectory. Keep Git in the invocation directory so relative repository overrides resolve consistently. Apply-backend rebases use manual recovery. Standalone merge, cherry-pick, revert, and `git am` states are ineligible.
- Treat side selection as whole-file replacement. Confirm once per invocation (`resolve` interactively, `-f` or `HUG_FORCE=true` for scripts). `-y` alone returns exit 3. Preview is read-only. Confirmation, explicit preview, and errors stay visible under `--quiet`.
- Preserve the editor, hooks, and todo actions. Resume the batch only at a verified later rebase conflict. Let an empty plain pick advance only when the saved policy permits dropping it. Leave a recreated merge with no staged tree change in place for an explicit merge commit. Preserve deliberate pauses and failures for manual recovery.
- Run side selection with exclusive use of the invoking worktree’s index and rebase state during the command. Recheck before publication and before continuation to detect intervening changes in the supported flow. Git’s index lock protects each individual write.
- Use Make test targets. In this checkout `make test` runs unit and integration tests. The Bash and Python library targets cover the rest of the suite.

## File responsibilities

| File | Change |
| --- | --- |
| `git-config/lib/hug-git-rebase` | Read worktree-local state, share the `rb` guard’s path lookup, resolve exact paths, and manage continuation. |
| `git-config/bin/git-rbc-current` and `git-config/bin/git-rbc-other` | Parse the flags, show help, and call the shared resolver with a fixed side. |
| `git-config/bin/git-rb` | Report the actual rebase outcome and offer side-pickers or manual recovery appropriate to the stop. |
| `tests/lib/test_hug_git_rebase.bats` and `tests/lib/test_hug-git-kit.bats` | Verify worktree-local state, the existing guard, and the resolver export. |
| `tests/unit/test_rbc_sides.bats` and `tests/unit/test_rb.bats` | Exercise real conflicts, safety, exit status, and guidance. |
| `docs/commands/rebase.md`, `README.md`, and `git-config/lib/README.md` | Document the CLI and the shared rebase entry points. |

---

### Task 1: Read the stopped rebase in the invoking worktree

**Files:** Modify `git-config/lib/hug-git-rebase`, `tests/lib/test_hug_git_rebase.bats`, and `tests/unit/test_rb.bats`.

**Interfaces:** `rebase_read_stop snapshot state_name` writes a worktree-wide `git ls-files -u -z` snapshot to a caller-owned file and fills a caller-owned associative array. On success `state[kind]` is one of `replay`, `recreated-merge`, `manual-rebase`, `apply-rebase`, `am`, `merge`, `cherry-pick`, `revert`, `unsupported`, or `none`. For the merge backend it returns `action`, `step`, `oid`, `orig_head`, `onto`, and the full `head` commit ID when available. Capture `merge_head` as a single full commit ID for a recreated merge. Return `verified_step` and `drop_empty` as booleans defaulting to `false`. Keep the no-argument interface of `rb_assert_no_rebase_in_progress`.

- [ ] **Write a failing state test.** In the existing library fixture, commit `first.txt` and `nested/anchor` on `main`, branch `side-state` there, and commit different versions of `first.txt` on the two branches. Back on `main`, create the linked checkout with `hug wtc side-state -y` and record `linked=$(hug wtl --path-only side-state)`. Pause a real merge-backend rebase with `git -C "$linked/nested" rebase --merge main`. Check exit 1 and conflict output. Assert that the reader returns the linked checkout’s stopped commit and that the primary checkout reports `none`:

  ```bash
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
  ```

  Add two independent repos named `repo` and `$'repo\n\n'` under one temp parent, each with a paused rebase and a different stage 3 blob. Make a fixture-local `.git` symlink in the parent point to `repo/.git`. From `$'repo\n\n'/nested`, verify the reader sees only that repo's conflict with default discovery and with `GIT_DIR=../.git GIT_WORK_TREE=..`. The symlink makes a Git call that moves to the second repo's root with those overrides read the first repo's state. Keep the existing start-guard cases for both backends and call the guard from the nested linked worktree. Run `make test-lib TEST_FILE=test_hug_git_rebase.bats` and verify that the new reader test fails because the function is absent.

- [ ] **Keep Git in the invocation directory.** Reuse `git rev-parse --git-path` for the shared metadata lookup. Git can emit a relative or absolute path. Use it from the same directory and propagate query failures. Query the fixed metadata names directly so paths containing newlines remain intact. Keep both backend directory checks in the start guard. Share the apply-directory marker classification with the stop reader. The guard tells users to use `git am --continue` or `git am --abort` for a standalone mail application, and `hug rbc` or `hug rba` for a rebase. If the markers are missing or contradictory, report the state directory and direct the user to `git status`. A metadata lookup failure blocks `rb` before backup creation. For commands taking root-anchored pathspecs, scope Git's pathspec settings to the individual call:

  ```bash
  rebase_pathspec_git() {
    GIT_LITERAL_PATHSPECS=0 GIT_GLOB_PATHSPECS=0 \
      GIT_NOGLOB_PATHSPECS=0 GIT_ICASE_PATHSPECS=0 git "$@"
  }
  ```

- [ ] **Implement the stop reader.** Reset the output array and check the exit status of `rebase_pathspec_git ls-files --full-name -u -z -- ':(top)'` when writing the snapshot. If both backend directories exist, return `unsupported` and offer manual inspection. A failed `git am -3` started inside a paused rebase can create that combination. With only `rebase-apply` present, require exactly one marker. The `rebasing` marker identifies an apply rebase and `applying` identifies `am`. Report incomplete or contradictory backend state as `unsupported`. With neither backend, classify the worktree via `MERGE_HEAD`, `CHERRY_PICK_HEAD`, or `REVERT_HEAD`, or as `none`. Treat conflicting operation markers as `unsupported`. With merge-backend state, start at `manual-rebase`. Read the last nonblank, noncomment row of `done` and normalize `p/pick`, `r/reword`, `e/edit`, `s/squash`, `f/fixup`, `m/merge`, `b/break`, and `x/exec`. Keep deliberate stops separate from eligible conflicts even when Git normalizes abbreviated todo entries. Verify decimal `msgnum`, the stopped SHA against `git rev-parse --verify --quiet 'REBASE_HEAD^{commit}'`, and the rebase’s `orig-head` and `onto`. A merge action needs its local `MERGE_HEAD`. A replay action requires `MERGE_HEAD` to be absent. Both require `CHERRY_PICK_HEAD` and `REVERT_HEAD` to be absent. At `edit`, the presence of `rebase-merge/amend` means the replayed commit has already reached its deliberate pause. Return `manual-rebase` even if unmerged paths appeared later and the saved amend OID differs from the current `HEAD`. Keep this rule specific to `edit`. Git can create `amend` at a genuine `squash` or `fixup` conflict. Verified replay metadata remains available with an empty unmerged snapshot for manual recovery. Classify a stop as `replay` or `recreated-merge` only after all its eligibility checks pass and the snapshot contains unmerged entries. Set `drop_empty=true` for a plain `pick` with `drop_redundant_commits` present and `keep_redundant_commits` absent. Treat absent stop markers as manual recovery and genuine query failures as errors.

- [ ] **Capture the input commits.** Resolve worktree-local `HEAD` to a full commit ID. For a merge action, read `MERGE_HEAD` from the same worktree and require exactly one valid commit ID. Send multi-parent or ambiguous merge inputs to manual recovery. Keep both IDs available after the unmerged snapshot clears. Within one stop, compare the input IDs together with the rebase and step identity before checkout, before index publication, and before continuation. A later stop reached by Git can have a different `HEAD`.

- [ ] **Verify and commit.** Update the existing synthetic apply-rebase cases in `tests/lib/test_hug_git_rebase.bats` and `tests/unit/test_rb.bats` to include the `rebasing` marker. Add a real `git am` conflict case that asserts mail-specific recovery and no backup. Test an apply directory without either marker and require an inspection message. Run `make test-lib TEST_FILE=test_hug_git_rebase.bats` and `make test-unit TEST_FILE=test_rb.bats`. Stage the library and both test files with `hug a` and commit with `hug c -F -`, using WHY/WHAT/HOW/IMPACT and the subject `refactor: read rebase stop state in the invoking worktree`.

### Task 2: Resolve the selected side through one command path

**Files:** Create `tests/unit/test_rbc_sides.bats`. Modify `git-config/lib/hug-git-rebase`, `git-config/bin/git-rbc-current`, `git-config/bin/git-rbc-other`, `tests/lib/test_hug-git-kit.bats`, and `git-config/lib/README.md`.

**Interfaces:** Consume Task 1’s readers. Implement `rbc_resolve side all dry_run`, taking `current` or `other` and two Bash booleans. Use `rbc_select_entries snapshot stage oid_width paths_name modes_name oids_name` for parallel indexed arrays. Share the selected-stage preflight with `rb` so its guidance offers only choices that can resolve every path at that stop. The resolver owns state comparison, authorization, and continuation. These functions share the existing Bash library and output helpers.

- [ ] **Add failing linked-worktree tests.** In the new BATS file load `../test_helper`, use `TEST_REPO=$(create_test_repo)` and `cleanup_test_repo`, set `GIT_EDITOR=true`, unset inherited `HUG_FORCE` and `HUG_YES`, and disable Gum except for confirmation tests. Add `first.txt`, `second.txt`, `unrelated.txt`, and `nested/anchor` to a common commit. On `topic` make one commit per conflict file, each adding a separate nonconflicting file so stage 2 can still leave a nonempty commit. On `main` change both conflict files. Create the linked worktree for `topic` with `hug wtc topic -y` and capture `LINKED` with `hug wtl --path-only topic`. Run `git -C "$LINKED/nested" rebase --merge main` and assert the first conflict is genuine. Use distinct base and topic contents.

  ```bash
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
  }
  ```

  Call each helper from a fresh test for each command, and assert both nonconflicting files in the batch result. Add a primary-checkout case where a clean replay edits one hunk and a later replay conflicts in another hunk of the same file. Assert that stage 2 includes the earlier replay. Run `make test-unit TEST_FILE=test_rbc_sides.bats` and expect linked cases to hit the old no-rebase guard. For one batch test use `--all -fq`, check the same final tree and success exit, and assert that ordinary Hug progress is suppressed.

- [ ] **Add preview, confirmation, and isolation tests.** Compare HEAD, full staged and unmerged records, raw conflict file contents, and the sequencer’s step and paused ref before and after each rejected or previewed call. This snapshot helper uses the explicit paused ref so it works for either a rebase or the sibling merge:

  ```bash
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
  ```

  For plain and batch invocations exercise `--dry-run --quiet` and assert the file and side are displayed with identical snapshots. Then exercise `-y --quiet` and require exit 3 and `requires --force`. Call `enable_gum_simulation` and `setup_gum_mock` in the confirmation tests. Use `HUG_TEST_GUM_INPUT=cancel` for a declined prompt. Use `HUG_TEST_GUM_RESPONSES='resolve|cancel'` for successful batch completion, so a second confirmation would cause the test to fail. Run `teardown_gum_mock` and clear the response sequence in teardown. For isolation, branch `merge-side` at the common base, change `first.txt` there, and merge it into the divergent `main` while `topic` is paused in its worktree. Run both side-pickers on `main` and compare both repositories’ snapshots using `MERGE_HEAD` and `REBASE_HEAD` respectively. Assert that the paused rebase and unrelated merge are untouched.

- [ ] **Plan each stop before writing.** Capture successful `ls-files -u -z` output in invocation-local temporary storage. Read records with `IFS= read -r -d ''`, remove the first tab separator, and group the ordered entries by exact path. Use indexed arrays so path values are never array expressions. A slot has one requested mode and object, or an empty mode to indicate a missing stage. Accepted modes are `100644`, `100755`, and `120000`. A Git index entry for a submodule or a missing stage requires manual resolution. In a preview include blocked paths without writing. The file format boundary is:

  ```bash
  fields=${record%%$'\t'*}
  path=${record#*$'\t'}
  IFS=' ' read -r mode oid stage extra <<< "$fields"
  ```

  Validate the tab and metadata fields and use the full stopped commit's OID length as the index object ID width. For preview and prompts quote filenames with `printf '%q'`. Make `--all` explicit about repeating the same Git stage across later stop types. Render explicit previews and required confirmation details even if ordinary chatter is suppressed. For actual mutations call `prompt_confirm_danger resolve "Taking a side can overwrite edits to conflicted files"` once. Immediately before checkout, compare the worktree-local stopped step and unresolved entries against the captured state. Use an invocation-local temporary directory and ensure all temporary files are cleaned on exit.

- [ ] **Refuse directory/file collisions before checkout.** A literal Git pathspec can also match descendants, and both checkout and index publication can displace files across a directory/file boundary. In preflight, read all stage records with `rebase_pathspec_git ls-files --full-name --stage -z -- ':(top)'`. Block a selected path if a distinct indexed path is its ancestor or descendant, at any stage. Compare path components literally. For example, `name/child` is below `name`, and `name-suffix` is separate. Treat a Git read failure as an operational error. For filesystem inspection only, capture the absolute root with `captured=$(git rev-parse --show-toplevel && printf '.')`, require a final `$'\n.'`, and strip that delimiter with `${captured%$'\n.'}`. Check parent components in order from the root. Block a symlink or existing nondirectory ancestor. At the selected path, block a directory that is present as a directory entry (`-d` and `! -L`), even if it contains only untracked files. Report blocked paths in previews and require manual resolution before touching any of the paths at the stop. Repeat preflight after confirmation. Check the filesystem again immediately before each checkout, and recheck index collisions before publication in case a checkout hook changed related paths.

- [ ] **Check that the stages match the rebase inputs.** For each unmerged path, compare the exact mode and object ID of stage 2 with the entry in the captured `HEAD` tree. Compare stage 3 with the entry in the stopped commit for a replay or `MERGE_HEAD` for a recreated merge. For a replay, compare stage 1 with the entry in the replayed commit's parent and require stage 3 to differ from that base. Use an empty base for a root commit and require manual recovery if the replay has multiple parents. For a recreated merge, Git can combine multiple merge bases, so this check compares stages 2 and 3. A missing stage matches only an absent entry. A foreign conflict can coincidentally match both sides on a path the replay never changed. A suitable lookup is `rebase_pathspec_git --literal-pathspecs ls-tree --full-tree -z "$commit" -- "$path"`. Check the exit status, read the NUL record, and match the path verbatim. A query failure is an operational error. Report a mismatch as a path requiring manual resolution, including renamed paths whose stages were relocated. Apply this check to the complete stop before any mutation and reuse it for both side choices and `rb` guidance. After confirmation, recheck the input commit IDs and the unmerged snapshot along with the filesystem and index preflight.

- [ ] **Check out and stage the recorded entries.** Use `rebase_pathspec_git checkout "$checkout_flag" -- ":(top,literal)$path"` for each path. Stop at the first Git checkout error and report its path. Leave unmerged stages available for retry. Prepare the complete packet first. In the resolver re-read and compare the stop, input commit IDs, and full NUL snapshot after checkout and packet preparation, immediately before the single index write:

  ```bash
  for i in "${!paths[@]}"; do
    oid=${oids[i]}
    printf -v zero '%0*d' "${#oid}" 0
    printf '0 %s\t%s\0%s %s\t%s\0' \
      "$zero" "${paths[i]}" "${modes[i]}" "$oid" "${paths[i]}" || return 1
  done > "$packet" || return 1
  ```

  After the final state comparison, publish with `git update-index -z --index-info < "$packet"`. The paths in the packet are root-relative even when Git is invoked from a subdirectory.

  Check each packet write and Git’s exit status explicitly. A failed packet write stops before calling `update-index`. For each resolved file compare `rebase_pathspec_git ls-files --full-name --stage -z -- ":(top,literal)$path"` with `printf '%s %s 0\t%s\0' "$mode" "$oid" "$path"`. Use files and `cmp -s` for byte-for-byte comparisons. Verify there are no unmerged entries and the stopped step still matches before continuing. Decide only from state and queries that succeeded. On a staging or verification failure, report the failed path or index batch and leave the rebase paused with Git’s diagnostics.

- [ ] **Continue and classify the result.** For each supported replay or recreated merge run `git diff --cached --quiet --no-relative --no-ext-diff --ignore-submodules=none HEAD --`. Interpret 0 as empty, 1 as a staged change, and other codes as errors. An empty plain pick proceeds only with the saved drop policy. For a verified empty pick that needs input, print the choices to edit and stage, keep with `git commit --allow-empty -C REBASE_HEAD` followed by `hug rbc`, or explicitly skip with `hug rbs`. Include `--signoff` in the manual pick command when the sequencer records it. For a recreated merge whose staged tree matches its first parent, return 1 with `MERGE_HEAD` and all sequencer state still in place. To preserve both parents, direct the user to run `git commit --allow-empty --edit -C REBASE_HEAD`, then `hug rbc`. If the user wants to adjust the resolution, direct them to edit and stage the changes before continuing. A re-invocation after staging must still recognize either empty state and give the same recovery guidance. A recreated merge with a nonempty tree diff uses normal Git continuation.

  Run `git rebase --continue` and capture the exit status. Re-read the stop, snapshot and rebase origin/destination. A successful Git return with no rebase state and no unresolved paths is complete. A confirmed later conflict has the same `orig-head` and `onto`, an increased decimal `msgnum`, matching `stopped-sha` and `REBASE_HEAD`, and an eligible todo action with unresolved paths. A later step may reuse the same OID. In plain mode print `Resolved the current conflict. Rebase paused at the next conflict.` and return Git’s nonzero status. In batch mode repeat the same Git side from preflight. When Git advances to a verified later step with no unresolved records but a staged change, stop in both modes with Git's nonzero status or 1. Tell the user to inspect `git diff --cached` and run `hug rbc` if the staged resolution is correct. Git can stage a previously recorded resolution through `rerere` and still stop. Keep Git’s existing `rerere` settings. On a deliberate `edit` or `break` pause, return Git’s status for plain mode or 1 for an incomplete batch. A failure, nested operation, or unresolved files after the rebase ends leaves the state for manual recovery and returns nonzero. Only report completion on the verified completion path.

- [ ] **Keep the recovery command consistent with the rebase.** For a verified empty pick or recreated merge, read the worktree-local signing option. Read `rebase-merge/gpg_sign_opt` as a single `-S` or `-S<key>` argument. An absent file means use `--no-gpg-sign` for the merge backend. An unreadable or malformed file requires manual inspection. Render the argument with `printf '%q'` and never evaluate the file. For a plain pick, add `--signoff` when `rebase-merge/signoff` is present. If the sequencer records commit-date overrides (`cdate_is_adate` or `ignore_date`) or custom trailers (`trailer`), tell the user which original options to preserve when making the manual empty commit. For a recreated merge, also tell them to keep both parents. In these cases, leave the exact keep command to the user.

- [ ] **Wire both commands.** Keep `--search-meta` and common help before repo checks. Consume the exact `--all` token before calling `parse_common_flags`, preserving the remaining arguments and explicit `--` boundary. Both `--all -f -q` and `--all -fq` must reach the same resolver options. Otherwise the unknown `--all` forces the common parser into its fallback, which leaves `-fq` unparsed. After `check_git_repo` delegate once:

  ```bash
  rbc_resolve current "$finish_all" "${dry_run:-false}"
  ```

  Pass `other` for `git-rbc-other`. Remove the old `abort_if_no_rebase_conflict`, `rebase_pick`, and `rebase_finish_all` only after both callers use the resolver. Replace the export assertion in `test_hug-git-kit.bats` with `declare -F rbc_resolve`. Update the library reference to describe `rebase_read_stop` and `rbc_resolve`.

- [ ] **Pin alternate stops and failure paths.** Build these variations on independent fixture repositories.

  | Case | Fixture and assertions |
  | --- | --- |
  | Exact index and unusual path | Use `$'file [x],\tname\nnext.txt'` as the first conflict, set stage 3 executable, and configure `sed 's/^topic:/normalized:/'` as a clean filter in fixture-local Git config with a corresponding `info/attributes` entry after the rebase pauses. Capture stage 3 and an unrelated staged entry. Assert stage 0 preserves the chosen mode and OID and the unrelated entry. Make the payload start with `topic:` so the filter changes it, then assert Git continuation refuses, HEAD stays at the same stop, and the index contains the exact chosen entries. Use rebase state and exit status for the refusal assertion because Git can report it as an unresolved conflict even when there are no unmerged stages. |
  | Invocation directory and pathspec | Reuse the two paused repos and test resolution from the nested directory of the newline-named repo with the relative overrides and `GIT_LITERAL_PATHSPECS=1`. Use a literal metacharacter in a root-level conflict and preserve a dirty lookalike's contents. Assert the selected stage is staged even if Git stops on the dirty path. Compare the distractor's raw index, HEAD, conflict file and state. Separately enable `diff.relative=true` in a standard linked-worktree case and assert a root-level staged change allows continuation from `nested`. |
  | Missing stage | On `topic` delete a path which `main` edits. At the modify/delete stop, `rbc-current -f` should identify the missing stage. Compare snapshots and HEAD before and after. |
  | Directory/file collisions | Replace a regular conflict file with a directory containing an untracked edit after the rebase stops. In preview and with force, require a collision diagnostic and preserve the edit, index and sequencer. Include an ordinary conflict in the same stop to assert preflight precedes all checkout. For index-only collisions, preserve real paused sequencer state and use `update-index --index-info` to write a stage 0 entry at the related path before writing the selected higher-stage entry. Verify the two entries coexist and the obstructing index path is absent on disk. Run this for a staged ancestor and a staged descendant. Assert preflight leaves every stage record and worktree file intact. |
  | Failing checkout or index update | Resolve the actual Git path with `type -P git`, then insert a fixture-local shim first in `PATH`. Delegate all other calls and return 1 before writing for the specific checkout or index publication call. Require the initial unmerged snapshot and pending HEAD, and check that continuation was never called. Run separate cases for both failure steps. For the index write, the shim can create a fixture-local `index.lock` immediately before delegating to Git so the rejection exercises Git's actual index locking. This keeps the lock out of the earlier checkout step. |
  | Index changes before publication | Have a fixture-local path checkout hook stage a distinct manual resolution for the selected file before returning. Assert that the final unmerged snapshot differs, that Hug stops before `update-index` or continuation, and that the manual stage 0 entry remains. |
  | Checkout hook changes the selected path | Install a fixture-local `post-checkout` hook after the rebase pauses. For path checkout (`$3` equals `0`), have it replace `first.txt` with a literal marker and return 0. Capture stage 3 before running `rbc-current -f`. Assert native continuation fails at the current step, stage 0 still holds the selected OID, and the worktree still contains the hook’s edit. |
  | Checkout hook advances HEAD | After the rebase pauses at a pick, create a fixture commit with the current `HEAD` tree and parent. Have a fixture-local path checkout hook point detached `HEAD` at that commit. Verify the unmerged records and sequencer markers still match. Require Hug to stop before index publication and continuation, preserving the hook's HEAD change for inspection and leaving the unmerged records intact. |
  | Editor failure | Use `GIT_EDITOR=false` for `rbc-current --all -f`. Assert that the first selection is staged, the step and HEAD remain pending, and the second stop was not handled. |
  | Deliberate pause | Enable `rebase.abbreviateCommands` and insert `b` after the first pick with a fixture sequence editor. Verify that native Git reaches a deliberate pause, regardless of how it renders the token in `done`. Assert that plain mode reports the pause and preserves Git's zero exit status, while batch mode returns 1 as incomplete. Both preserve the remaining todo. |
  | A later resolution staged by rerere | Enable `rerere.enabled` and `rerere.autoupdate`. Give both conflict files the same base, receiving and incoming contents so their conflict preimages match. Taking stage 3 at the first stop learns a resolution. At the second stop Git stages that resolution and returns 1. Assert that each mode leaves the staged resolution and sequencer in place, prints review-and-continue guidance, and does not continue a second time. |
  | Autostash conflict | Before starting the two-stop rebase, make an unstaged edit to the second conflict file on the topic branch. Start with `git rebase --autostash --merge main` and take stage 2 in batch mode. Both commits have a separate nonconflicting change. Assert there is no rebase directory after Git continuation but the file is still unmerged. Require a nonzero Hug result and a recovery diagnostic without a completion banner. |
  | Nested conflict | With `--reschedule-failed-exec` insert `exec git merge --no-edit merge-side` after the first pick. Make that merge conflict on a separate file. Assert the batch preserves `MERGE_HEAD` and the nested unresolved file. |
  | Conflicts after an edit pause | Mark a clean first pick as `edit` and confirm Git stops with `amend` recorded. In separate fixtures run a conflicting merge, cherry-pick, revert, or stash apply on a different path while paused. For stash apply, amend the stopped commit first so the saved amend OID differs from HEAD. Both side-pickers must refuse and preserve the outer rebase, any nested operation heads, the raw index, and working-tree contents. Also test `git am -3` with both backend directories present. Check both modes and assert neither checkout nor `rebase --continue` ran. |
  | Stash conflict after staging a replay | At an ordinary pick conflict, stage the valid resolution and then apply a stash that conflicts on a different, unchanged path. Confirm that the saved stop, paused object and operation heads would pass the sequencer checks alone. In a second fixture make stage 2 and stage 3 of the stash conflict match `HEAD` and `REBASE_HEAD` at that path. Require both side-pickers to refuse in both fixtures and preserve the staged replay, stash conflict, and rebase state. |
  | Relocated conflict | On main, rename a multiline file and change a line. In topic, change that same line at the old path. Confirm Git puts the unresolved stages at the new path. Require the preview to identify the path for manual resolution and a forced invocation to leave the conflict intact. |
  | A genuine interactive replay conflict | Mark a conflicting pick as `edit`, then test a conflict at a `squash` or `fixup` in a separate fixture. Require side selection to reach the stage with the expected blob. The `edit` conflict has no `amend` marker before resolution. The `squash` or `fixup` fixture can have that marker and still be eligible. Also replay an unrelated root commit onto `main` with `--root --onto main` and verify that an add/add conflict with no stage 1 remains eligible. |
  | Empty pick | Use a one-file feature commit with no nonconflicting change, then select stage 2. With drop policy, assert completion without a new empty commit. With keep and stop, assert the state remains paused with no staged diff and the verified keep and skip guidance. Use `--empty=ask` where Git lacks the `stop` spelling. Repeat keep with `--signoff`, run the documented manual keep command, and verify the replay subject and requested trailer after continuation. |
  | Empty recovery options | Exercise an explicit signing key with a path containing a space, and a rebase started with `--no-gpg-sign` while `commit.gpgSign=true`. Assert the suggested arguments preserve the original setting for both an empty pick and an empty recreated merge. Where SSH signing is available, generate a fixture key and check the actual commit signature after manual recovery. Exercise `--committer-date-is-author-date` as a case that must get manual metadata guidance, and custom `--trailer` where supported. |
  | Backend refusal | Start a real `git rebase --apply` conflict and check manual `hug rbc` guidance. In a fresh repo, apply `git format-patch -1 --stdout topic` to divergent `main` using `git am`, assert it fails, and verify the side-pickers leave the mail state untouched without suggesting `hug rbc`. |
  | Recreated merge | Give `topic` and `merge-side` different versions of a file, merge and resolve once on `topic`, then advance `main` independently. Start `git rebase --rebase-merges main`. At the recreated merge record `HEAD`, `MERGE_HEAD`, and `REBASE_HEAD`. In a fresh fixture per side, verify the contextual banner and selected contents. Stage 3 produces a tree change and continuation preserves both parents. Stage 2 produces the first parent's tree and must stop with both heads and sequencer state intact. Run the documented manual recovery and assert the same two parents, original message, and an empty first-parent diff. |

- [ ] **Verify and commit.** Run `make test-unit TEST_FILE=test_rbc_sides.bats`, `make test-lib TEST_FILE=test_hug_git_rebase.bats`, and `make test-lib TEST_FILE=test_hug-git-kit.bats`. Commit the task files together with `hug a` and `hug c -F -` under `fix: resolve rebase conflicts in the invoking worktree`.

### Task 3: Align help, conflict guidance, and the command reference

**Files:** Modify `git-config/bin/git-rb`, both side-picker scripts, `tests/unit/test_rb.bats`, `tests/unit/test_rbc_sides.bats`, `docs/commands/rebase.md`, and `README.md`.

**Interfaces:** Consume `rebase_read_stop` for `rb` and reuse the resolver’s side descriptions. Keep `rb`’s setup, authorization, and backup hint. Preserve nonzero native Git statuses and return 1 when Git reports success but leaves an incomplete result.

- [ ] **Write failing guidance tests.** Extend the existing `rb` conflict test to assert `rbc-current`, `--theirs`, `rbc-other`, `--ours`, and `hug rbc`. At a modify/delete conflict where topic deleted the file, assert `rb` offers only stage 2 and manual recovery. Repeat the content-conflict fixture with `git config --local rebase.backend apply` and require manual guidance without side-pickers. Add a failure before replay with a fixture Git shim returning an error for `git rebase <target>`. Require the real error and verify the guidance omits actions that require active rebase state. Add an autostash case in which the feature commit changes one file while main and the dirty topic worktree change a second file. Set `rebase.autoStash=true` and run `hug rb main -f --no-backup`. Verify the feature commit was rebased, Git saved the stash, the second file remains unmerged, no rebase state remains, and Hug exits 1 with a recovery message and no rebase-continuation or success hint. In `test_rbc_sides.bats`, change to `"$BATS_TEST_TMPDIR"` outside a repo. Call each installed `git-rbc-*` script directly for `--help` and `--search-meta` to exercise discovery. Test `hug help rbc-current` and `hug help rbc-other` as the out-of-repo user entry points. The `hug rbc-* --help` form can be exercised inside a fixture repo. Verify that help explains both Git flags and the `--force` requirement. Run both targeted unit files and check the new expectations fail against the previous wording.

- [ ] **Update the command guidance and help.** Read the current state and unmerged index after Git returns, whatever its status. Report success only with Git status 0, no active operation, and no unmerged entries. If Git reports success but the rebase has ended with residual conflicts, return 1 and direct the user to inspect `git status` and resolve those conflicts. Also return 1 if state cannot be read after apparent success. At an eligible stop, run the same read-only preflight for each side and list only the available sides, using the resolver’s contextual descriptions. Give `hug rbc` and `hug rba` guidance for an active rebase, and give stage-and-continue guidance for an apply rebase. Preserve Git’s error on a generic failure. Both side-picker banners and their help use the same mapping. Document `--all` as repeating an index stage, `--dry-run` as a current-stop preview, `--quiet` as progress suppression, and `--force` as the explicit script authorization.

- [ ] **Update the command reference.** In `docs/commands/rebase.md` explain whole-file replacement, worktree-wide scope from a subdirectory, the merge-backend boundary, eligibility and pause behavior, and how scripts pass `-f`. Explain both stop types and use examples such as `hug rbc-current --dry-run` and `hug rbc-other --all -f`. Add the two names and one-line side descriptions to the README rebase command list, with a link to the rebase reference for authorization and recovery.

- [ ] **Run final validation.** Re-run focused unit and Bash library tests through Make. Then run `make sanitize-check`, `make test`, `make test-lib`, `make test-lib-py`, and `make docs-build`. If frontend dependencies are absent, run `npm ci` from the worktree using the checked-in lockfile before the docs build. Read each result and run `git diff --check`. Exercise the sequencer fixtures on a newer Git installation when available, using the same Make targets and a separate executable on PATH.

- [ ] **Commit.** Stage the Task 3 files with `hug a`, use `hug c -F -` under `docs: explain rebase side selection and recovery`, then verify the worktree status and commit contents.

## Evidence and verification boundary

- On Git 2.43.0, the linked fixture built with `hug wtc` and `hug wtl --path-only` paused from `nested` as expected. The existing side-picker failed at the old worktree guard. Raw index, worktree and sequencer snapshots stayed the same. With the revised Git calls, both side choices and exact staging passed across two SHA-256 linked-worktree conflicts on Git 2.43.0 and 2.54.1. The conflicts were outside the caller's subdirectory and included literal metacharacters and a leading dash. The primary worktree's index and HEAD stayed unchanged.
- Git 2.43.0 and 2.54.1 distinguished apply rebase from standalone `git am` with the same backend markers. On both versions the saved drop and keep markers matched the requested policy, but native continuation dropped the conflict resolution after taking a side that made it empty under keep and ask or stop as well as drop. The manual empty commit command preserved its message and empty diff on Git 2.43.0.
- On Git 2.43.0, an abbreviated todo `b` was recorded as `break` and native continuation returned 0 with the todo still present. An autostashed change also conflicted after native continuation returned 0 and removed the rebase state. A completion check needs both the state and the unresolved index.
- The actual Gum confirmation helper rejected when Gum was disabled, accepted a single `resolve` response after enabling simulation, and rejected a second prompt with the sequence `resolve|cancel`.
- On Git 2.43.0 and 2.54.1, native continuation after selecting the first parent's tree silently omitted a recreated merge. The explicit empty merge commit plus continuation preserved both parents on both versions. Selecting the second parent in the Git 2.43.0 fixture changed the index tree and native continuation retained both parents.
- On Git 2.43.0, exact staging worked with a sparse checkout, a symlink, and `core.filemode=false`. An actual index lock rejected stage publication without altering unmerged entries. With a clean filter that changes the selected content, the exact staging step preserved the OID and unrelated staged entries, and Git stopped on continuation.
- The installed scripts and `hug help rbc-current` worked outside a repository. The normal `hug rbc-current --help` dispatcher required a repository. The baseline shared flag parser rejected `-fq` when `--all` was present.
- On Git 2.43.0 and 2.54.1, conflicts after a deliberate `edit` retained matching outer rebase markers. Merge, cherry-pick, and revert also wrote their own operation heads. A conflicting stash apply wrote none. The recorded `amend` marker distinguished deliberate `edit` from a conflict while replaying an `edit` action. On Git 2.43.0 it remained after a manual amend and appeared at genuine `squash` and `fixup` conflicts as well. On both versions a nested `git am -3` conflict left both backend directories present and removed `REBASE_HEAD`.
- With Git 2.43.0, the existing `hug rb` reported success after an autostash conflict while the index remained unmerged. Git 2.54.1 also returned zero from native rebase with the index unmerged and saved the stash.
- On Git 2.43.0 and 2.54.1, a path checkout hook changed a selected file while the unmerged index stayed unchanged. Exact staging preserved the selected OID and native continuation stopped with the hook’s edit intact. An index update with a malformed trailing record failed without publishing its earlier valid records.

- On Git 2.43.0 and 2.54.1, bare Bash command substitution selected a neighboring repo when the intended root ended with two newlines. A sentinel preserved the path bytes, but changing directories still redirected relative `GIT_DIR` and `GIT_WORK_TREE` to a different paused repo. Keeping the invocation directory preserved the intended Git context on both versions. The root-anchored pathspecs, root-relative index packet and native continuation all worked from that directory. Command-scoped pathspec settings prevented `GIT_LITERAL_PATHSPECS=1` from producing a falsely empty snapshot. Both versions excluded staged changes outside the caller's subdirectory with `diff.relative=true`; `--no-relative` restored the worktree-wide comparison. A later replay removed the caller directory’s last tracked file, and native Git preserved the directory and completed.
- On Git 2.43.0 and 2.54.1, `checkout --theirs` succeeded and deleted the untracked contents of a directory occupying a conflicted file's path. With Git 2.43.0, a real `recursive` strategy conflict left a stage 0 descendant and a stage 3 file at its parent. The literal checkout removed the descendant's worktree edit, and exact index publication removed its stage 0 entry. A `resolve` strategy conflict reproduced the inverse with a staged ancestor. A direct `--index-info` fixture reproduced both index layouts on both versions. A Bash preflight prototype detected both layouts, the directory containing untracked files, and symlink and file ancestors. It allowed a symlink at the selected path and a separate path with the same initial characters.
- A separate process staging the selected path after the final comparison was overwritten by the stale index batch on Git 2.43.0 and 2.54.1. The batch still passed the proposed post-write checks. On Git 2.43.0, the checkout hook could stage its own resolution before the final comparison. Holding Git’s lock while preparing a scratch index blocked the other writer for ordinary and split indexes, but `post-index-change` received the scratch index.
- On Git 2.43.0 and 2.54.1, applying a conflicting stash after staging the actual replay left `REBASE_HEAD` and the saved sequencer step intact. Selecting the stash's stage 3 then let native continuation include the unrelated stash edit. Tree-entry checks from a subdirectory accepted a real SHA-256 content conflict, a modify/delete conflict, and a recreated merge. The replay's base, receiving tree and incoming tree matched all three stages for conflicts in `pick`, `reword`, `edit`, `squash`, and `fixup`. An add/add conflict while replaying a root commit had only stages 2 and 3. The checks rejected both the stray stash stages and a variant that matched the two input trees on a path unchanged by the replay. A genuine rename/modify conflict whose stages moved to a new path required manual recovery.
- On both versions a path checkout hook advanced detached `HEAD` to a commit with the same tree. The unmerged index and saved rebase metadata stayed the same, and native continuation used the new parent. The input-ID check catches that change before publication. Both versions retained the resolve-undo index records after exact staging. Both also kept a requested sign-off trailer when the manual empty-pick command included `--signoff`.
- An already active standalone `git am` hit the existing start guard's rebase-specific advice, but native `git rebase --continue` refused on both Git versions. After staging a resolution, `git am --continue` completed the patch. On both versions, replaying two identical conflicts with `rerere.autoupdate` staged the second resolution, returned 1, and left the rebase paused with no unmerged entries.
- On Git 2.43.0 and 2.54.1, native continuation and manual empty-pick recovery agreed on SSH signing when the manual commit used the saved `-S<key>` argument or `--no-gpg-sign` for a rebase started with signing disabled. A bare manual commit did the opposite in both fixtures. The signing-aware empty-merge command also preserved both parents on both versions. A bare manual commit lost the timestamp change from `--committer-date-is-author-date` and `--reset-author-date`. On Git 2.54.1 it also lost a custom trailer saved in `rebase-merge/trailer`.

The probes cover these Git and prompt behaviors in disposable fixtures. Implementation still needs to verify the new BATS cases, the Hug CLI end to end, and the remaining Git-version and platform matrix. The tree comparisons verify that stages agree with the rebase inputs at each path. Another operation can produce identical entries on a path the replay changed, and Git can leave the same sequencer markers in that case. The planned checks also leave a window between the last comparison and Git acquiring the index lock. Concurrent writers in the same worktree would require a separate design that preserves the normal index observed by Git hooks.
