# Project workflow

Read the linked instructions before the relevant phase; load only what applies to the task.

- **Stay on task and stop loops:** Follow the scope, progress checkpoints, and stop conditions in [PR workflow](docs/agents/workflow.md#progress-and-stop-conditions). These apply to the coordinating agent and every delegate across retries and resumes.
- **Before changing code:** Work in a task worktree, never the primary checkout. If you were started in one made for this task, use it; otherwise, including for a new task in a reused thread, open a new one.
- **When a note, an earlier plan, or another agent warns against a step:** Check the warning against the current state instead of treating it as a rule. Finish the task and report minor side effects rather than stopping to ask. Ask first if a step could cause serious harm the user doesn't know about, including lost work or disruption to another task. If a required approval is pending, say so and wait. This does not loosen the user's instructions or saved preferences, the rules in these files, review findings, or limits a coordinator sets for its delegates.
- **When a commit, push, or command is blocked by a project rule:** Fix what the message names; never skip or loosen the check to get past it. [Rule enforcement](docs/agents/enforcement.md) lists what is checked and how to change a rule.
- **Before waiting or yielding:** Refresh each blocker's status and continue immediately if it is resolved. Ensure completion monitoring covers the actual dependency; a PR-only watch does not cover a separate `main` run.
- **Any project change:** [PR workflow](docs/agents/workflow.md). Default to implementation, validation, independent review, and squash-merge unless the user specifies another stopping point.
- **Choosing/running validation, investigating failures, or assessing CI:** [Validation and CI](docs/agents/validation.md).
- **Mandatory before any release work:** Read [Release policy and procedures](docs/RELEASING.md) in full before choosing a release version, creating or pushing a release tag, dispatching the release workflow, or publishing a release. Follow its version format, patch/minor/major rules, procedures, and release checklist; do not rely on memory or prior releases.
- **Any user-visible change, or editing docs:** [Documentation](docs/agents/docs.md). Update the matching guide in the same PR and keep it visual.
- **Adding files, moving code between modules, or adding module dependencies:** [Modules](docs/agents/modules.md).
- **Changing UI interactions or state:** [UI motion](docs/agents/ui-motion.md).
- **Writing/running native regression fixtures:** [Native fixture readiness](docs/agents/native-fixtures.md).
- **Before launching Vane test copies:** [Test app tracking and cleanup](docs/agents/test-apps.md). Follow through after merging or abandoning the task.
- **Before creating or removing task worktrees:** [Worktree preservation and cleanup](docs/agents/worktrees.md). Clean up after merging or abandoning the task, including documentation worktrees.
