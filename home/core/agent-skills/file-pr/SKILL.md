---
name: file-pr
description: File a concise pull request. Use when the user asks to file, open, or create a PR.
---

# File PR

Check whether a PR for this branch already exists. Fetch and review the diff
against the base branch (usually `origin/main`) to make sure it matches the
goal and holds nothing unrelated.

## Ready or draft

Open it ready for review unless the user asked for a draft. Automated
reviewers (e.g. Claude Code Review) run only on ready PRs. Don't request
human reviewers unless asked.

## Title

PR titles usually become commit messages, so follow the repo's conventions
(check recently merged PRs). Prefer a title that says why the change matters:

> ❌ perf(server): negotiate permessage-deflate on the websocket
>
> ✅ perf(server): cut websocket frame size by 70%+ with gzipping

## Description

Tell the story briefly: the problem or motivation first, in plain terms from
the user's original request, then why and how the change solves it. Don't
lead with an inventory of changes:

> ❌ Removed implicit workspace carry-over from every "new thread" entry point (cmd+n, sidebar buttons, command palette). Deleted buildContextualThreadOptions and startNewThreadInProjectFromContext.
>
> ✅ My "new worktree" default was ignored when starting new threads on existing worktrees. New threads now always follow the configured defaults instead of copying the current thread's workspace.

- Add one line on how the change was verified when the diff doesn't make it
  obvious (repro, command output, manual scenario).
- Keep the harness's standard attribution line unless the user asked to drop
  it.
- No section headers or testing matrices. Don't hard-wrap prose. Follow the repo's PR template only as far as it requires.
- Check the title and body for secrets and private details.

If `gh pr create` fails on GraphQL rate limits, use REST:
`gh api repos/<owner>/<repo>/pulls -f title=... -f head=... -f base=... -F body=@<file>`.

Don't post a follow-up PR comment unless the request needs one; then use
`leaving-pr-comments`. If the user also asked to ship or babysit it, continue
with `ship-pr` or `babysit-pr`.
