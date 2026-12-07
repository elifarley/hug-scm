# Intent: Make rebase conflict side selection clear and worktree-aware

Author: Codex. Status: draft.

## Problem

When a rebase pauses, Hug asks users to choose between `rbc-current` and `rbc-other`. Their help and progress messages use labels such as “target branch” and “incoming changes” for the same side, although “incoming” can also describe the commit Git is replaying. A wrong choice replaces the conflicting file with the wrong version. With `--all`, Hug applies that choice at each remaining conflict. [elifarley/hug-scm#362](https://github.com/elifarley/hug-scm/issues/362)

Both commands also check a literal `.git/rebase-merge` directory. A linked worktree has a `.git` file and its own Git metadata directory, so Hug rejects an active rebase there before it looks for conflicts. The same literal path appears in the batch loop. Separately, `rbc-current --all` expands an unset variable before batch resolution starts. The batch loop also treats a stop with no unresolved files as a reason to skip. A failed editor can leave a fully resolved index at such a stop, so skipping could drop a commit with real changes.

## Proposed outcome

A user can tell which version Hug will select from each command’s help, Hug’s rebase conflict guidance, and the banner printed before resolution. Preserve the existing side mapping and describe it in terms of the two versions Git can check out. The `hug rb` conflict guidance offers the side-pickers only when the current worktree has unresolved conflicts in a rebase using the merge backend.

| Command | Version selected when replaying an ordinary commit | Git checkout flag |
| --- | --- | --- |
| `hug rbc-current` | The commit being replayed | `--theirs` |
| `hug rbc-other` | The rebased history so far, starting from the branch or commit the user rebased onto | `--ours` |

For example, during `hug rb origin/main`, `rbc-current` selects the file as it exists in the feature commit Git is replaying, and `rbc-other` selects the file from the history built on `origin/main`, which can already include earlier replayed commits. [Git checkout documentation](https://git-scm.com/docs/git-checkout#Documentation/git-checkout.txt---ours)

Both side-pickers use the invoking worktree’s rebase state and resolve conflicts across that worktree, including when invoked from a subdirectory. A plain invocation selects and stages the chosen version of each unresolved file at the current stop, then asks Git to continue. If Git pauses at a later conflict, Hug reports that the first conflict was resolved and the rebase is paused at the next one. With `--all`, Hug applies the same choice at subsequent conflict stops and reports completion only after the rebase finishes.

If a selected version cannot be applied or staged, Hug reports the path and stops before continuing the rebase. With `--all`, Hug respects deliberate pauses such as an interactive `edit` and reports failures such as an editor error with guidance to resume manually. Skipping a commit requires a verified reason for the stop and permission from the empty-commit policy.

## Affected users and systems

- Git users resolving a paused rebase in a primary checkout or linked worktree, including scripts that already use the command names or `--all`.
- The two side-pickers, their shared rebase helpers, `hug rb` conflict guidance, and the rebase command reference.

## Constraints

- Keep the existing command names and their selected Git sides. Swapping the sides would change the files selected by existing scripts and conflict with the current command reference. Describe whole-file selection and honor `--quiet` for new progress messages.
- Use the same worktree-aware Git path lookup as the existing `hug rb` guard. Require a paused rebase with unresolved files in the invoking worktree before taking action. Rebase state belonging to a sibling worktree, a merge, or a cherry-pick cannot authorize either command.
- Resolve paths relative to the invoking worktree’s root so the path Git reports identifies the same file even when the caller is in a subdirectory. Apply each side choice to the exact unresolved path and preserve unrelated paths. If a side has no file version, handle a selected deletion explicitly or stop for manual resolution.
- Verify both commands against real conflicts in a linked worktree and assert the file contents they select. Include an invocation from a subdirectory with a conflict outside that directory. Use multiple conflict stops to verify that a plain invocation reports the next pause and that `--all` continues through both stops for either side choice.
- Verify that a worktree with an unresolved merge refuses the side-pickers even when a sibling worktree has a paused rebase. Verify that a failed continuation leaves the pending commit available for manual recovery.

## Open questions

- The issue illustrates the opposite naming. The recommended approach is to keep the existing mapping and explain it everywhere users choose a side. New names based on “replayed commit” and “rebased history” would be clearer in isolation, with the cost of supporting more command names. Swapping the existing mappings would require a migration because it would reverse what installed scripts select.
- The reported failure uses Git’s merge backend. Keep both modes of each side-picker scoped to that backend. For an identified apply-backend rebase, give users a manual continuation path. Apply-backend automation would need its own validation, including distinguishing that rebase from an in-progress `git am`.
- The side-pickers can replace conflict edits in a rebase started outside Hug. The spec must address the repository’s confirmation and dry-run rules for destructive operations and identify any effect on non-interactive callers.
- Choosing the rebased-history version can leave an empty commit. Define when Git’s empty-commit handling can proceed automatically and when Hug must leave the decision to the user. Git can also pause to recreate a merge, where the banner needs wording that accurately describes the selected index stage. [Git rebase documentation](https://git-scm.com/docs/git-rebase)
