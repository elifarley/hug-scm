# Intent: Make rebase conflict side selection clear and worktree-aware

Author: Codex. Status: draft.

## Problem

When a rebase pauses, Hug asks users to choose between `rbc-current` and `rbc-other`. Their help and progress messages use labels such as “target branch” and “incoming changes” for the same side, although “incoming” can also describe the commit Git is replaying. A wrong choice replaces the conflicting file with the wrong version. With `--all`, Hug applies that choice at each remaining conflict. [elifarley/hug-scm#362](https://github.com/elifarley/hug-scm/issues/362)

Both commands also check a literal `.git/rebase-merge` directory. A linked worktree has a `.git` file and its own Git metadata directory, so Hug rejects an active rebase there before it looks for conflicts. The same literal path appears in the batch loop. Separately, `rbc-current --all` expands an unset variable before batch resolution starts.

## Proposed outcome

A user can tell which version Hug will select from each command’s help, Hug’s rebase conflict guidance, and the banner printed before resolution. Preserve the current command behavior and describe it in terms of the two versions Git can check out.

| Command | Version selected during a rebase | Git checkout flag |
| --- | --- | --- |
| `hug rbc-current` | The commit being replayed | `--theirs` |
| `hug rbc-other` | The rebased history so far, starting from the branch or commit the user rebased onto | `--ours` |

For example, during `hug rb origin/main`, `rbc-current` selects the file as it exists in the feature commit Git is replaying, and `rbc-other` selects the file from the history built on `origin/main`, which can already include earlier replayed commits. [Git checkout documentation](https://git-scm.com/docs/git-checkout#Documentation/git-checkout.txt---ours)

Both side-pickers use the invoking worktree’s rebase state throughout resolution. A plain invocation resolves conflicts at the current stop and asks Git to continue. With `--all`, Hug applies the same choice at subsequent conflict stops and reports completion only after the rebase finishes. Failed resolution or continuation leaves the user with an accurate status and a way to resume manually.

## Affected users and systems

- Git users resolving a paused rebase in a primary checkout or linked worktree, including scripts that already use the command names or `--all`.
- The two side-pickers, their shared rebase helpers, `hug rb` conflict guidance, and the rebase command reference.

## Constraints

- Keep the existing command names and their selected Git sides. Swapping the sides would change the files selected by existing scripts and conflict with the current command reference.
- Use the same worktree-aware Git path lookup as the existing `hug rb` guard. Require a paused rebase with unresolved files in the invoking worktree before taking action. Rebase state belonging to a sibling worktree, a merge, or a cherry-pick cannot authorize either command.
- Verify the actual file contents selected by both commands and demonstrate that `--all` carries the same choice across multiple stops. Cover a linked worktree with a real conflict and confirm that invoking the command from a checkout without its own paused rebase refuses safely.

## Open questions

- The issue illustrates the opposite naming. The recommended approach is to keep the existing mapping and explain it everywhere users choose a side. New names based on “replayed commit” and “rebased history” would be clearer in isolation, with the cost of supporting more command names. Swapping the existing mappings would require a migration because it would reverse what installed scripts select.
- The reported failure uses Git’s merge backend. Keep batch resolution scoped to the merge backend for this fix and give users a manual continuation path for a rebase using the apply backend. Supporting automatic resolution with the apply backend would need its own validation, including distinguishing it from an in-progress `git am`.
