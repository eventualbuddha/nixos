---
name: council
description: Trigger this if the user says 'council', or asks several models to review a change until they agree.
---

# Council

Before the first round, run the repo's checks and fix known issues so
reviewers spend their time on real problems.

## Reviewers

Run read-only reviewers in parallel, one flagship model per provider at high
reasoning effort. Default: Claude Fable and Gemini Neon, plus GitHub Copilot
when that provider is signed in. Use whichever models the user names instead.
If a provider is unavailable, say so and continue with the rest; don't
substitute silently.

Give each the same brief: repo path, base SHA, intent, what's out of scope,
and check results. Ask for real bugs, broken callers, and mismatches with the
intent; flag unneeded code and low-value tests; skip style unless it hides a
bug.

## Rounds

1. Collect every reviewer's findings. Verify each against the code yourself.
2. Shuttle findings between reviewers: send each one the others' findings and
   ask it to agree, dispute with evidence, or refine. Repeat until they agree
   or reach a deadlock (at most 3 rounds unless the user asks for more).
3. Don't edit files during the rounds.

## Report

Report in the thread, not on the PR: the agreed findings with
recommended fixes, the disputed ones with each side in a line or two, and
what you'd decline as nits or scope creep. Then let the user approve fixes
item by item. Make each approved fix its own commit. If the fixes would grow
the PR meaningfully, say so before making them.
