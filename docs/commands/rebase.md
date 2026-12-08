# Rebase (r*)

Rebase commands in Hug help you **rewrite commit history**. The main goal is to maintain a clean, linear project timeline by re-applying your commits on top of another branch.

This is a powerful tool and should be used with care, especially on branches shared with others.

## Quick Reference

| Command | Memory Hook | Summary |
| --- | --- | --- |
| `hug rb` | **R**e**b**ase | Rebase the current branch onto another |
| `hug rbi` | **R**ebase **I**nteractive | Interactively edit commits in the current branch |
| `hug rba` | **R**ebase **A**bort | Abort a rebase in progress (safe escape) |
| `hug rbs` | **R**ebase **S**kip | Skip the current commit and continue |
| `hug rbc` | **R**ebase **C**ontinue | Continue rebase after **manual** conflict fix |
| `hug rbc-current` | **R**ebase **C**ontinue (with) **Current** | Resolve conflict with **current** version & continue |
| `hug rbc-other` | **R**ebase **C**ontinue (with) **Other** | Resolve conflict with **other** version & continue |

## Initiating a Rebase

> [!NOTE]
> A rebase can also be initiated by other commands, such as [`hug bpullr`](branching.md#hug-bpullr) when pulling changes from a remote branch. The conflict resolution workflow described below applies in those cases as well.

### `hug rb <branch-name>`
-   **Description**: Updates your current branch by re-applying its commits on top of the latest commit from `<branch-name>`. This is the standard way to update a feature branch with the latest changes from `main`. A backup branch is automatically created in the `hug-backups/` namespace before rebase starts.

- **Examples**:
  ```shell
  # Rebase current branch onto main (backup auto-created, warn-tier prompt)
  hug rb main

  # Non-interactive rebase (warn-tier authorized — for scripts/CI)
  hug rb main -y

  # Preview what would happen (commits, backup name, auth flag — zero side effects)
  hug rb main --dry-run

  # Rebase with NO backup (danger-tier — needs -f)
  hug rb main --no-backup -f
  ```

  Roughly equivalent to the raw-Git ritual `git branch backup-$(date +%s) && git rebase main`,
  but with collision-proof backup naming (`hug-backups/YYYY-MM/DD-HHMM[SS[-N]].<base>`),
  honest exit codes, and a faithful preview.

-  **Safety**: **Never rebase a public branch** that others have pulled and are working on. This command can also cause merge conflicts if both branches modified the same files. The `-y` flag authorizes the rebase non-interactively (warn-tier); `--no-backup` requires `-f` (danger-tier).

### `hug rbi <commit-ish>`
-   **Description**: Starts an **interactive rebase**, opening an editor with a list of commits from your branch. It allows you to clean up your history *before* merging by letting you `pick`, `reword`, `edit`, `squash`, `fixup`, or `drop` commits.
-   **Example**:
    ```shell
    # Interactively edit the last 3 commits
    hug rbi HEAD~3

    # Interactively edit all commits since branching from 'main'
    hug rbi main
    ```
-   **Safety**: This rewrites history. Use it only on local branches that you have not yet shared.

## Rebase Conflict Workflow

> [!TIP] 💡 Key Concept: Which side is "current"?
> At a paused rebase, the two conflict stages have precise meanings, and the
> side-pickers name them the same way everywhere — command help, runtime
> banner, `hug rb` conflict guidance, and this page:
>
> - **`rbc-current`** — the commit being **replayed** right now (index stage 3,
>   `git checkout --theirs`). While `hug rb main` replays your feature commits,
>   that is your feature side. In a recreated merge (`--rebase-merges`), it is
>   the side being merged into the current rebased `HEAD`.
> - **`rbc-other`** — the **rebased history so far** (index stage 2,
>   `git checkout --ours`): the target branch plus every commit already
>   replayed before this one. In a recreated merge, it is the current rebased
>   `HEAD` side.

The following commands are used when a rebase is **paused** due to a conflicting commit.

### `hug rba`
-   **Description**: This is your "undo" button. It completely **aborts** the entire rebase operation and returns your branch to the state it was in before you started.

### `hug rbc`
-   **Description**: After you have **manually** resolved a merge conflict (opened the files, edited them, and staged them with `hug a`), run this command to continue to the next commit.

### `hug rbs`
-   **Description**: Skips the current commit and continues with the rebase. This is rarely needed but can be useful if a commit's changes are no longer relevant.

### `hug rbc-current [--all]` / `hug rbc-other [--all]`
-   **Description**: Resolve the conflict paused in your worktree by taking one recorded side, then let Git continue.

-   **Side selection** — the two commands map to Git's conflict stages:

    | Command | Ordinary commit replay | Merge being recreated by `--rebase-merges` |
    | --- | --- | --- |
    | `hug rbc-current` | The commit being replayed (`--theirs`, index stage 3) | The side being merged into the current rebased `HEAD` (`--theirs`, stage 3) |
    | `hug rbc-other` | The rebased history so far (`--ours`, index stage 2) | The current rebased `HEAD` side of the merge (`--ours`, stage 2) |

-   **Behavior**:
    - **Without `--all`**: resolves every unresolved path at the **current** stop, stages the recorded blobs, and asks Git to continue once. If Git pauses again at a later conflict, rerun the picker.
    - **With `--all`**: repeats the same side — the same index stage — at every **later** conflict (replayed commits and recreated merges alike) until Git finishes or needs your input.
    - **Whole-file replacement**: each conflicted file is replaced **entirely** by the chosen side. Edits to parts of the file outside the conflicted hunks are discarded. Already staged changes on other paths are left to Git's normal `rebase --continue` behavior.

-   **Scope**: the **entire invoking worktree**, even when you run the command from a subdirectory (including via `hug -C`). Conflicts anywhere in that worktree are covered, and the rebase being resolved is the one paused in *that* worktree — a sibling worktree's rebase or merge is never touched.

-   **Eligibility and pauses**: the pickers drive a merge-backend rebase paused at an ordinary replayed commit (`pick`/`reword`/`squash`/`fixup`, including a conflict inside an `edit` before its deliberate pause) or at a recreated merge. They **refuse** — listing the paths that need manual resolution — when the chosen side has no usable entry (for example the deleted side of a modify/delete conflict), when a path holds a gitlink or unsupported mode, when stages were relocated by a rename, or when a directory/file collision would be displaced. Stops that are not conflicts at all — a deliberate `edit` or `break` pause, a nested merge/cherry-pick/revert/`git am`, an already-resolved or empty stop — are left in place for manual recovery.

-   **The apply-backend boundary**: an apply-backend rebase (`git rebase --apply`, or `rebase.backend=apply`) keeps stage 1–3 records in the index like a merge, but carries no merge-backend sequencer metadata for the pickers to verify against, so the pickers refuse it even though the conflict looks identical in `git status`. Resolve and stage the files manually, then run `hug rbc`. Standalone `git am` conflicts are likewise left to `git am --continue` / `git am --abort`.

-   **Preview before you decide** — `--dry-run` shows the side, the unresolved paths, and any paths that need manual resolution at the current stop, without touching files, the index, refs, or rebase state:

    ```shell
    # Preview what the "current" side would do at this stop
    hug rbc-current --dry-run

    # Take the "other" side here AND at every later conflict, non-interactively
    hug rbc-other --all -f
    ```

-   **Safety — how scripts pass `-f`**: taking a side can overwrite hand edits to conflicted files, so this is a danger-tier action. Interactively you confirm by typing `resolve` (once per invocation). Non-interactive callers pass `-f` / `--force` (or set `HUG_FORCE=true`); `-y` alone is refused with exit 3. `--quiet` suppresses ordinary progress, while previews, prompts, and errors stay visible. All conflict and preflight checks remain in effect under `--force`.

## Resolving Conflicts with `rbc-current` and `rbc-other`

Here's a practical guide to using these powerful aliases. Our demo repo has a special branch, `feature/rebase-conflict-demo`, created specifically for this tutorial.

### Step 1: Set Up the Scenario

First, let's get into the right state. We'll start a rebase that we know will cause a conflict.

```shell
# Switch to the feature branch
hug b feature/rebase-conflict-demo

# Attempt to rebase it on top of main
hug rb main
```

This will fail, and you'll see a message like this, indicating a conflict in `conflict.txt`:

```
CONFLICT (content): Merge conflict in conflict.txt
error: could not apply fa4f2bf... feat: Modify conflict file on feature branch
hint: Resolve all conflicts manually, mark them as resolved with
hint: "hug a <conflicted_files>", then run "hug rbc".
hint: See "git help rebase" for details.
```

### Step 2: Choose a Resolution Strategy

Now, you have a choice: the version **incoming** at this stop (the commit being replayed — `current`) or the version **replayed so far** (`other`). In this tutorial `hug rb main` replays a single feature commit, so `current` happens to be your feature edit and `other` happens to be `main`'s version — for the general mapping (including recreated merges), see the [Key Concept above](#rebase-conflict-workflow).

#### Option A: Keep Your Changes with `rbc-current`

If you want to resolve the conflict by keeping the incoming version — here, the changes from your current branch (`feature/rebase-conflict-demo`) — use `rbc-current`.

```shell
hug rbc-current
```

The rebase will complete successfully. If you check the contents of the file, you'll see it contains the text from your feature branch:

```shell
$ cat conflict.txt
This is a line from the feature branch.
```

#### Option B: Keep the Replayed-so-far Version with `rbc-other`

If you made a mistake, you can always undo the rebase and try again.

```shell
# Undo the last operation (the rebase)
hug undo

# Now, let's try again, but this time we'll take the version replayed so
# far ('other' — here, main's edit)
hug rb main
# ... conflict message appears again ...

hug rbc-other
```

Now the rebase is complete. If you inspect the file, it will have the version from the `main` branch:

```shell
$ cat conflict.txt
This is a line from the main branch.
```

By using these commands, you can resolve rebase conflicts in a single step without manually opening files.
