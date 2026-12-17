---
name: catch-up
description: Trigger this if the user says 'catch up' or 'catch me up'.
---

# Catch Up

Get the user back into an old thread with minimal effort: what it is, whether
it still matters, and what to do next. **Report and suggest only.** Change
nothing (no rebase, push, close, comment, cleanup, or settle) until the user
picks an action.

## 1. Check whether the work is still needed

Fetch `origin` and check live GitHub and the current default branch:

- Was this thread's PR merged or closed?
- Does the problem still exist on the default branch, or was it fixed,
  removed, or superseded by newer architecture?
- Is a teammate further along (a merged fix or a further-along open PR)?
- Would the branch still rebase cleanly, and does the implementation still
  fit (changed APIs, invariants, moved or deleted paths)? Check in a scratch
  worktree or with `git merge-tree`; don't touch the thread's worktree.
- Is anything running that this thread started (dev servers, watchers,
  PR watches, temp databases)? Identify each by recorded handle.

## 2. Report

Summarize in plain English so the user can scan it in 15 seconds (no commit
logs or diff play-by-play):

- **What this is:** one sentence on the problem and why it matters.
- **Where it's at:** PR/issue link, what's built, CI/review state, and how far
  behind the base it is.
- **Recommendation:** one of
  - **Continue:** what's left (1–3 bullets) and the next step, e.g.
    `modernize` then `ship-pr`.
  - **Rework:** the goal holds but the implementation no longer fits; the
    smallest credible rewrite.
  - **Drop:** the evidence, and exactly what dropping would do (PRs/issues to
    close with a one-line reason, a note on a teammate's PR, processes to
    stop by handle).
- **Settle:** whether to settle the thread. In T3 Code, settling lets T3's
  own worktree cleanup remove the worktree later, so suggest it whenever the
  work is done or dropped instead of deleting worktrees yourself.

## 3. After the user picks

Do only what they chose. Post any GitHub comment through
`leaving-pr-comments`. Never merge or close a teammate's PR. Stop processes
only by recorded handle (task ID, PID after checking its command line), never
by port or pattern. Settle last (`t3_thread_organize` with `settle` in T3
Code), and only if every step succeeded.
