---
name: babysit-pr
description: Monitor a pull request through review and CI. Use when the user asks to monitor, watch, or babysit a PR.
---

# Babysit PR

## Waiting

Never write your own polling or `sleep` loop. Use one watcher per PR:

- **In T3 Code:** handle current checks and comments first, then call
  `watch_pull_request` and end your turn. Call `unwatch_pull_request` before
  handing off, blocking, or asking the user a question.
- **Outside T3 Code:** run `scripts/pr-wait <pr> [--repo owner/name] --until green`
  from this skill's directory (exit 0 = condition met or merged, 1 = needs
  action, 2 = bad input). Its `ready` mode waits for Greptile or Macroscope;
  use it only in repos that run one of those.

If a wake needs no action, end your turn silently. On GitHub rate limits,
check `gh api rate_limit --jq .resources.graphql` and use REST endpoints
(`repos/<owner>/<repo>/pulls/<n>`, `.../commits/<sha>/check-runs`).

## Review bots

Bot reviews often don't appear in `requested_reviewers`. Look at check runs
(`commits/<sha>/check-runs`) and the timeline (`issues/<n>/timeline`):

- **Claude Code Review:** a `Claude Code Review` check run (pending while it
  runs); findings arrive as review comments from `claude`. A
  `Claude Approvals` check may then post an APPROVED review. Re-trigger with an
  `@claude review` comment (a comment, so it needs the user's OK per
  `leaving-pr-comments` unless already authorized).
- **Copilot:** a `review_requested` timeline event for Copilot plus a
  `copilot-pull-request-reviewer` check run; it can submit APPROVED reviews.
  Re-request it through the API's bot reviewer route, not a user login.
- **CodeRabbit:** advisory. Fix real bugs it finds; never wait on it.
- Read `.macroscope/check-run-agents/*.md`, if present, before acting on
  Macroscope findings.

## Acting on findings

- Act only on checks and comments newer than the latest push. Verify every
  finding against the code, and separate real breaks from CI flakes (re-run a
  flake; reproduce a real failure locally before pushing a fix).
- Fix and push real issues. Prove each fix; keep a permanent test only if it
  meets the repo's testing bar.
- For findings you'd decline, and for any reply or resolution, draft the
  responses and get the user's OK (`leaving-pr-comments`). Never silently
  ignore a finding: report it with your reason.
- Keep the PR small. If fixes start growing it meaningfully, stop and check
  with the user.
- Amend only while no human reviewer has been requested; after that, add new
  commits.

## Base branch and merge

- `git fetch` and check the base before calling the PR ready. If `BEHIND`,
  `DIRTY`, or new base commits touch this PR's files, rebase (subject to the
  amend rule above: once a human reviewer is requested, merge the base in or
  ask first).
- If another PR makes this one obsolete, unwatch, report it, and ask before
  closing.
- Merge only when the user asked for it (directly or by confirming a
  `ship-pr` flow); otherwise unwatch and report that the PR is ready.
