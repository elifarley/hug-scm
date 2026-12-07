# Rebase conflict sides and linked worktrees

Status: Draft for review. [elifarley/hug-scm#362](https://github.com/elifarley/hug-scm/issues/362) · [Approved intent](../intents/2026-12-07-rbc-side-semantics-and-linked-worktrees-intent.md)

## Command behavior

Both commands operate on the Git rebase paused in the invoking worktree. A call from a subdirectory, including via `hug -C`, covers conflicts anywhere in that worktree. A plain call resolves the current stop and asks Git to continue once. `--all` repeats the same side choice at later rebase conflicts until Git finishes or needs user action.

| Command | Ordinary commit replay | Merge being recreated by `--rebase-merges` |
| --- | --- | --- |
| `hug rbc-current` | The commit being replayed (`--theirs`, index stage 3) | The side being merged into the current rebased `HEAD` (`--theirs`, stage 3) |
| `hug rbc-other` | The rebased history so far (`--ours`, stage 2) | The current rebased `HEAD` side of the merge (`--ours`, stage 2) |

During `hug rb origin/main`, the rebased history starts at `origin/main` and can already include earlier replayed commits. Keeping the existing direction lets users and scripts retain their side choice. Reversing the directions would silently change the selected files. Adding aliases would expand the CLI while leaving the original names in use. [Git checkout and index-stage documentation](https://git-scm.com/docs/git-checkout#Documentation/git-checkout.txt---ours)

Each choice applies to the entire unresolved file. The help and the confirmation preview explain that this replaces even edits to parts of the file outside the conflicting hunks. Already staged changes on other paths are left to Git’s normal `rebase --continue` behavior.

Use the same descriptions in both commands’ help, the runtime banner, `hug rb` help and conflict guidance, and `docs/commands/rebase.md`. At a supported stop, `hug rb` offers the available side-pickers and manual continuation. At an apply-backend stop, it offers manual continuation. After Git returns, `hug rb` checks current worktree state before reporting the result. A successful exit requires completed replay and a resolved index. If Git returns zero but autostash restoration or another follow-up leaves unresolved paths after the rebase ends, report the remaining conflicts and return nonzero. If Git fails before a rebase conflict, retain the actual error. The rebase reference includes the confirmation flag for scripted use.

## Preview and confirmation

Both modes use Hug’s danger confirmation because they can overwrite hand edits to unresolved files. A backup branch can preserve the original commits while those edits exist only in the working tree. Apply the same rule to rebases started by Hug or directly in Git.

- `--dry-run` shows the selected side and the unresolved paths at the current stop, plus any paths that require manual resolution. With `--all`, it states that the choice would repeat at later conflicts. It exits after the preview without confirming or mutating the index, files, refs, or rebase state.
- Interactive users see the side, paths, and scope before the existing typed confirmation helper asks them to type `resolve`. Confirm once per invocation, including for `--all`. Cancellation leaves the current stop untouched.
- Non-interactive callers pass `-f` or `--force`, or set `HUG_FORCE=true`. An invocation with `-y` alone follows the existing danger refusal, exit 3. Scripts that previously used the bare commands must provide explicit authorization. Force bypasses confirmation and keeps all repository and conflict checks in effect.
- `--quiet` suppresses ordinary Hug progress output. Explicit previews, confirmation prompts, and errors remain available. Git’s own continuation output retains its normal behavior. Outside a repository, use `hug help rbc-current` or `hug help rbc-other`. The underlying scripts support `--help` and `--search-meta` for command discovery in that context.

## Rebase state and file selection

Both command scripts call one shared resolver in `hug-git-rebase` with the requested side and scope. Share the worktree-aware metadata lookup with `hug rb` and retain its existing guard against starting a rebase over one already in progress. Keep Git in the invocation directory so relative settings such as `GIT_DIR` and `GIT_WORK_TREE` continue to select the same repository. Resolve metadata with `git rev-parse --git-path` and use root-anchored paths for worktree-wide index queries and checkout. Preserve the bytes of the root, including trailing newlines, when inspecting files on disk.

The resolver requires a merge-backend rebase paused at a recognized replay or merge-recreation conflict, with unresolved index entries. Read the sequencer step number and require the recorded stopped commit to match worktree-local `REBASE_HEAD`. Check the last action in `done` to distinguish a replay from a recreated merge. Accept Git’s full and abbreviated todo actions. For a merge action, require a worktree-local `MERGE_HEAD`. For an ordinary replay, require that marker to be absent. A `CHERRY_PICK_HEAD` or `REVERT_HEAD` blocks both. If both backend state directories exist, leave them for manual inspection. An `exec` action can leave unmerged entries and its own operation state, so it also needs manual recovery.

A recorded `rebase-merge/amend` marker under an `edit` action identifies a deliberate pause after Git replayed the commit. A nested conflict at that pause can leave the outer `REBASE_HEAD`, stopped SHA, and action unchanged, even if the user has amended the paused commit. Refuse side selection there. Use the amend marker for this distinction only at `edit`. Git can also record it during a legitimate `squash` or `fixup` conflict.

The sequencer can also remain paused on a `pick` while a stash application creates a new conflict. Check both sides of every unresolved path against the commits for the current step. At that exact path, stage 2 must match the entry in `HEAD` and stage 3 must match the replayed commit or the single incoming parent of a recreated merge. Compare both mode and object ID, and require an absent tree entry for a missing stage. For an ordinary replay, stage 1 must match the replayed commit's parent, or an empty base for a root commit. The incoming commit must have changed the path relative to that base. Conflicts with stages relocated by a rename or other mismatched entries require manual resolution. [Git tree lookup documentation](https://git-scm.com/docs/git-ls-tree.html)

Recognize an apply-backend rebase using its `rebase-apply/rebasing` marker and direct the user to resolve and stage files manually, then run `hug rbc`. For a standalone merge, cherry-pick, revert, or `git am` conflict, report the active operation and leave it for manual resolution. If standalone `git am` blocks the start of `hug rb`, direct the user to `git am --continue` or `git am --abort`. A paused rebase with a resolved index directs the user to the recovery action for that stop. If a verified empty pick or recreated merge is still pending, show the corresponding empty-commit choices below.

Read the unresolved entries from `git ls-files -u -z`. Treat a failed Git query as an operational failure. Use literal paths rooted at the worktree top level. Preserve spaces, newlines, leading dashes, and pathspec metacharacters, and quote path names for people reading the preview. [Git pathspec documentation](https://git-scm.com/docs/gitglossary#Documentation/gitglossary.txt-aiddefpathspecapathspec)

For each stop:

1. Capture the complete unresolved index and check that every path has a usable entry on the chosen side before updating any files at that stop. Recheck preflight after any interactive confirmation. A missing stage, such as choosing the deleted side of a modify/delete conflict, or an unsupported entry such as a gitlink, requires manual resolution. Also stop for a selected path with an indexed ancestor or descendant, a directory at the path, or a symlink or file obstructing one of its parent directories. Git can displace those paths during checkout or staging. Report the path and leave all the conflict paths at that stop untouched.
2. Check out the chosen stage on each exact path, keeping Git’s normal checkout filters. On a checkout failure, report the affected path and leave the index entries unmerged. Earlier worktree updates at that stop remain available for inspection or retry.
3. Prepare the complete NUL-delimited input for one `git update-index -z --index-info` call. Recheck the active step, its input commit IDs, and the unmerged snapshot immediately before publishing the prepared batch. For each resolved path, clear its unmerged stages and insert the captured object and mode at stage 0. Use the repository’s object ID width for removal records. Staging the recorded entry directly preserves the selected blob even when a checkout followed by `git add` would apply a clean filter and change it. A staging or verification failure stops the command before continuation. [Git update-index documentation](https://git-scm.com/docs/git-update-index)
4. Ask Git to continue only after verifying that the selected entries match, the index has no remaining unresolved paths, and the same step and input commits are still active. Leave the user’s editor, hooks, and remaining rebase instructions in effect. If a checkout hook edits a selected file and Git refuses continuation, retain the staged choice and the hook’s worktree edit for inspection.

Use the same eligibility check and side descriptions for `hug rb` conflict guidance and the side-pickers. Offer a side only if all its paths pass preflight. Keep worktree-local state checks separate from mutation so help and previews can render without taking action. Side selection expects exclusive use of the invoking worktree’s index and rebase state for the duration of the command. Git locks individual writes. Independent commands in the same worktree can still change the index between a state check and that lock.

## Continuing and stopping

Read the state again after each Git continuation. The status code alone cannot distinguish a later conflict, a deliberate pause, and completion.

| State after Git continuation | Plain mode | `--all` |
| --- | --- | --- |
| Git succeeds, rebase state is gone, and the index has no unresolved paths | Report completion and exit 0. | Report completion and exit 0. |
| Git advances to a verified later rebase conflict in the same worktree | Report that the first stop was resolved and the rebase has paused again. Return Git’s nonzero status. | Apply the same side at the new stop. |
| Git advances to a later step with a staged resolution, for example from `rerere`, and pauses | Leave the resolution staged and tell the user how to review it before continuing. Return nonzero. | Same. |
| Git pauses deliberately, for example on `edit` or `break` | Leave the pause in place, report it, and return Git’s status. | Leave the pause in place and return a nonzero status because the batch is incomplete. |
| Git fails at the same step, stops in an unsupported state, or ends with unresolved paths such as a conflict reapplying autostashed changes | Report the actual state and leave it for manual recovery. Return nonzero. | Same. |

Verify progress using the merge sequencer’s current step and stopped commit, such as `msgnum`, `stopped-sha`, and the current action recorded in `done`. Require evidence of a new eligible stopped step and unresolved paths before repeating. An unchanged step with an editor error, a failed `exec`, or an unrecognized state stops the batch. Keep Git’s diagnostics visible. A later conflict may occur after intervening clean commits.

### Commits made empty by side selection

After resolving the paths, an ordinary replay can have no staged change relative to `HEAD`. Check that state before calling Git continuation. For a plain `pick`, let Git continue if the worktree’s merge sequencer explicitly records the drop policy in `rebase-merge/drop_redundant_commits` and has no conflicting keep marker. At other ordinary replay actions, or when the empty policy is keep, stop, or unknown, leave the pending commit intact and return nonzero. For a verified empty plain pick, the manual choices are to edit and stage a change, keep an empty commit with `git commit --allow-empty -C REBASE_HEAD` followed by `hug rbc`, or explicitly skip with `hug rbs`. Include `--signoff` in the keep command if the sequencer records that option. For other todo actions, report the action and direct the user to inspect the pending state with `git status`. Check the staged tree for a recreated merge as well. If it matches the first parent, stop with a nonzero status and keep `MERGE_HEAD` and the sequencer state. To preserve both parents, the user can run `git commit --allow-empty --edit -C REBASE_HEAD`, then `hug rbc`. If the staged tree differs, use normal continuation. Both Git 2.43.0 and 2.54.1 silently omitted the merge with an unchanged tree during native continuation. Both preserved the two parents when the user committed it explicitly first.

Include the saved signing option in either manual keep command. If the rebase requested custom dates or trailers, guide the user to preserve that metadata in the manual commit. [Git rebase signing and commit options](https://git-scm.com/docs/git-rebase.html)

Hug never calls `git rebase --skip` automatically. A clean index alone provides no reason to discard the pending commit. A local Git 2.43 probe showed that `git rebase --continue` after selecting a side that made a conflicted commit empty dropped that commit under `--empty=keep` and `--empty=ask` as well as `--empty=drop`. The explicit policy check keeps Hug from silently discarding a commit when the user expected to keep it or decide interactively. [Git rebase empty-commit options](https://git-scm.com/docs/git-rebase) · [Git 2.43 sequencer markers](https://github.com/git/git/blob/v2.43.0/sequencer.c)

## Regression coverage

Use BATS through the Makefile. Use real Git histories and assert the index, file contents, and rebase state in addition to help text and exit status.

- Exercise both commands against the first of two conflict stops in a linked worktree. Assert which file version lands, that plain mode reports the later stop, and that `--all` handles both stops for either side. Include an invocation from a subdirectory where the conflict is outside that directory. Keep primary-checkout coverage and show that the stage 2 choice can include an earlier replayed change.
- Keep a linked rebase paused while a sibling worktree has an unresolved merge. Invoking either side-picker from the sibling must leave both worktrees untouched. Cover an apply-backend rebase and standalone `git am` so the diagnostic sends only the real rebase to `hug rbc`.
- Exercise preview and declined or insufficient authorization for both modes without index or worktree changes. Verify that `-f` authorizes the selected side and that quiet mode still reports errors.
- Include an unusual valid filename, a clean filter that would change the re-added blob, and an unrelated staged path. Assert the original selected object and mode and preservation of the unrelated index entry. Cover relative Git overrides, a staged change outside a subdirectory with `diff.relative=true`, an on-disk directory in place of a conflict file, and indexed directory/file collisions. Cover a missing selected stage and a failed checkout or index update, including the remaining unmerged entries and the absence of Git continuation.
- Cover a failing commit editor, a deliberate interactive pause, a nested conflict after an `edit` pause, a failed `exec` that leaves unmerged entries, and a verified empty commit under drop and keep or stop policies. Check that failed or deliberate pauses preserve pending work. Exercise both sides of a recreated merge. Check that normal continuation preserves both parents when the staged tree changes, and that manual recovery preserves them when the tree matches the first parent.
- Cover a stash conflict after staging the genuine replay conflict, a rename that relocates the unmerged stages, and a checkout hook that moves detached `HEAD` while leaving the conflict stages unchanged. Verify that a manually kept empty pick preserves a requested sign-off.
- Cover `rerere` staging the next resolution without finishing the rebase. Verify that empty recovery reflects the saved signing mode and points out date or custom trailer options that need manual handling.
- Assert that `hug rb` offers both mappings at a supported conflict and reports residual autostash conflicts after replay. Verify that side-picker help works outside a repository. Run the existing targeted rebase tests and full suite with `make test` during implementation.
