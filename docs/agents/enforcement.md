# Rule enforcement

Rules a script can judge are enforced, not left to reading. A failure names the file and
line, what is not allowed, why, the fix, and the rule's page.

```mermaid
flowchart LR
  command[Agent command] -->|agent-guard.py| commit[Commit]
  commit -->|.githooks/pre-commit| push[Push]
  push -->|.githooks/pre-push| pr[Pull request]
  pr -->|required checks| main[main]
```

| Where | Runs | Can it be skipped? |
| --- | --- | --- |
| CI, `checks` | `scripts/check-rules.py` on the whole change | No: `main` requires it, administrators included. |
| `.githooks/pre-push` | The same, plus release tag format and no pushes to `main` | With `--no-verify`, which the agent guard refuses. |
| `.githooks/pre-commit` | The same on what is staged, plus no commits on `main` or, for agents, in a primary checkout that has worktrees | As above. |
| `.claude/settings.json` | `scripts/agent-guard.py` on every Claude Code shell command | It is a guard rail: a command inside a script gets past it. |

One gap remains: a pull request runs its own copy of the workflow and the checks, so one that
edits them can weaken them. That is why such a change stands alone, where it is easy to see.

Claude Code turns the git hooks on when a session starts. Anyone else runs
`git config core.hooksPath .githooks` once per clone. Check a branch by hand with
`python3 scripts/check-rules.py --base origin/main`.

## Changing a rule

Rules and their messages are in `RULES` in `scripts/check-rules.py`; reviewed exceptions are in
`EXCEPTIONS`. Every rule needs a case in `scripts/test-check-rules.py`, which fails without one.
A change to the checks cannot share a pull request with app code, so a rule is never quietly
loosened by the change that breaks it.

The one exception written in place is `// delay: <reason>` on a sleep in a test, for a test
that needs time to pass (for example, to show that nothing happens).

## What is enforced

| Page | Checked | By |
| --- | --- | --- |
| [Modules](modules.md) | Layers and declared imports; `package` instead of `public`; `package final class`; every `install()` called; hooks in `…Hooks.swift`; display links and `TimelineView` only in `vane`; no cross-module optimization in `vane`; size budgets; no UI in `VaneCore`; source paths that exist | `check-rules.py`, `check-modules.py` |
| [UI motion](ui-motion.md) | New `withAnimation` calls in the Mac app respect Reduce Motion and Battery Saver; every sheet, cover and pushed screen on iPhone has `motionPolicy()` | `check-rules.py` |
| [Native fixtures](native-fixtures.md) | No new fixed sleeps in tests | `check-rules.py` |
| [Documentation](docs.md) | Image format, size and alt text; diagram size; links; menu and settings paths match the app; removed labels leave the guides; new settings rows are in a guide | `check-rules.py` |
| [Test apps](test-apps.md) | No stopping Vane by name (`killall`, `pkill`, `pgrep`, `quit app`) | `check-rules.py`, `agent-guard.py` |
| [Worktrees](worktrees.md) | No forced removal; no agent commits in the primary checkout | `agent-guard.py`, `pre-commit` |
| [PR workflow](workflow.md) | No commits or pushes to `main` | hooks, GitHub |
| | Squash only; no `--admin`; branch protection untouched | `agent-guard.py` |
| [Releases](../RELEASING.md) | Tag format and one-step bumps; no nightly tags by hand; no caches in the release workflow | `pre-push`, `check-rules.py` |

## What still needs a person or a reviewer

- **Judgement:** staying on task, smallest path, progress checkpoints, when to ask, bounded
  delegation, choosing focused tests, whether a review was independent and its findings resolved.
- **Meaning:** whether a change is user-visible beyond a new setting, whether a guide or diagram
  is true, whether motion feels right, whether a hook runs per frame, patch or minor.
- **Evidence outside the repository:** that a page was read, test copies were quit, a failure was
  understood before a retry, or a release archive was tried on a clean Mac.
- **Pushing while checks run, and merging while `main` is red:** each has an exception (a push that
  fixes the failure; the merge that repairs `main`) a script can't recognize.
- **Website:** its media rules apply on the `website` branch, which has its own checks.
