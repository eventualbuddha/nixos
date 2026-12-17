---
name: ship-pr
description: Take a finished change through PR, CI, and review to merged or ready-for-a-human. Use when the user says "ship it", "ship this", "full send", or "full stop", or asks to open a PR and see it through.
---

# Ship PR

Take a change the user has reviewed from branch to a merged PR, or to a PR
waiting on a human reviewer. The user picks which; you suggest.

## 1. Review gate

The user reviews agent-written code before a PR exists. If they haven't seen
this change yet, stop: push the branch and hand it over with the worktree
path, the base SHA (`git merge-base HEAD origin/main`), and the spots worth a
close look. Continue once they say it's good (a "ship it" on the reviewed
change counts).

## 2. Suggest a flow

Recommend one and ask the user to confirm or switch (the harness question
tool, recommendation first, one line of reasoning each):

- **Merge on AI approval:** for chores, dev tooling, CI/config, dependency
  bumps, test-only changes, and very low-risk production changes (copy,
  logging, a narrow fix with an obvious failure mode). Merge once CI is green
  and the automated reviewer approves.
- **Human review:** for anything else touching production behavior, security,
  data handling, migrations, or hardware/driver paths, or when unsure. Ask
  who to request if the user hasn't said.

Name the deciding factor, e.g. "touches the tally path" or "only CI config".
If the user already named a flow or gate in the request ("merge when Claude
approves", "add Kofi when green"), use it without asking.

## 3. File and watch

1. Fetch and rebase onto the latest base, run the repo's checks, and fix what
   fails before pushing.
2. Open a ready-for-review PR with `file-pr` (draft only if the user asked).
3. Babysit with `babysit-pr`: fix real CI failures and real review findings,
   proving each fix; draft any replies for the user's OK.
4. For **human review**: once CI is green and bot findings are handled,
   request the reviewer, stop watching, and report.
5. For **merge on AI approval**: merge when the gate below passes, using the
   repo's normal method (never `--admin`). With auto-merge or a merge queue,
   wait until GitHub shows the PR merged.

## Merge gate (AI-approval flow)

All true on the latest commit:

- Required checks are green.
- The automated reviewer approved this head (e.g. a `Claude Approvals`
  APPROVED review, or Copilot's if that's the agreed gate).
- Every bot finding was fixed or reported to the user with a reason.
- No human review requests changes.
- The branch is up to date with the base and mergeable.

## Stop and ask

Unwatch and ask (recommendation first) when: a fix would grow the PR
meaningfully, a finding needs a trade-off call, the change can't be proved,
the PR looks obsolete, the automated reviewer won't approve after its
findings are addressed, or anything unexpected happens. If the user pushes
back on an open PR in the AI-approval flow, disable auto-merge before
investigating.

## Report

PR link, head SHA, flow used, state (merged / waiting on <reviewer> /
blocked), what CI and reviewers found and what you did about it, and any
decisions you made.
