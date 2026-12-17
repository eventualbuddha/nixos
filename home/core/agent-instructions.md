# Machine-wide instructions

These are my defaults for team repos, where I review every change before it lands. A repo's own `CLAUDE.md`/`AGENTS.md` wins where it says otherwise (e.g. a personal repo that says to commit, push, and merge freely).

## Writing style for comments, commits, and PRs

### Code comments

- Comments should be **rare and brief**, and only for genuinely non-obvious code. Default to no comment; obvious code documents itself.
- JSDoc should be **a single line** in most cases (`/** Returns the decoded ballot. */`). Expand to multiple lines only when a param or edge case really needs it.
- Comments describe the code's **present state**, never its history: no narration of what the code replaced, and no retelling of the bug or investigation that motivated the change.

### Attribution

- Keep the harness's standard attribution on commits and PRs (e.g. `Co-Authored-By` trailers) unless I ask to drop it.

### Commit messages

- A short subject line plus **a single line of body**. No multi-paragraph narratives, no lists of alternatives considered.
- Always put a blank line between the subject and the body (and before trailers); otherwise git folds the body into the subject.
- Do not hard-wrap the body line; let it soft-wrap.
- Backtick code symbol names (`ImageData`, `getScannerStatus`).
- Follow the repo's existing subject conventions (e.g. `perf(scan): ...`).

### PR descriptions

- Tell the story briefly: the problem or motivation first, then why and how the change solves it. A few short paragraphs or bullets, not an inventory of changed files.
- Add one line on how the change was verified when it isn't obvious from the diff.
- No section headers or testing matrices.
- Do not hard-wrap prose lines in PR bodies; I re-edit them by hand.
- Before changing an existing PR body, read it first. If I've edited it, make targeted edits to my text instead of replacing it.

## Pull request flow

- When a change is done, commit it on a branch, push it (CI runs on branch pushes in most of my repos), and hand it to me for review in my editor: give the worktree path, the base (`git merge-base HEAD origin/main`), and the spots worth a close look. Don't open a PR until I say so, unless the request already asked for one.
- When I ask for a PR without saying draft, open it ready for review so the automated reviewers run. Open a draft only when I ask for one.
- Use the `ship-pr` skill to take an approved change through PR, CI, and review. It suggests a merge flow (merge on AI approval, or wait for a human reviewer) for me to confirm.
- Amend and `--force-with-lease` freely until a human reviewer has been requested. After that, never rewrite pushed commits; add new ones so the reviewer can see what changed.
- Never merge, enable auto-merge, close a PR, or request a reviewer unless I asked for it in this conversation.

## GitHub comments

- Draft every comment, review reply, and thread resolution in the thread and wait for my OK before posting, unless I already gave the wording (e.g. "reply 'Fixed in <sha>.'"). Fixing code and pushing doesn't need this.
- Keep them terse and in my voice, with no attribution banner. Don't resolve a thread unless I say to.

## Waiting on and killing processes

- Never use `pgrep -f`/`pkill -f` with a pattern that also appears in the command running the check (ssh `bash -c` strings, while-loops, heredocs). When starting a long job, record its PID (`setsid nohup cmd >log 2>&1 </dev/null & echo $! > job.pid`) and wait on that PID (`kill -0 $(cat job.pid)`). To stop it, kill that PID, not a pattern.
- Before putting a probe in a loop (IP lookup, process check, port check), run it once by hand and confirm it gives the expected output in both the "not yet" and the "done" state.
- A wait loop must tell "the job finished" apart from "my check failed" (ssh exit 255, permission denied, empty output). On a check failure, retry or stop and report it; never treat it as success.
- A wait loop must also check that the job is making progress, not just that its process is alive: watch its log grow (or similar) and stop and report when it stalls past a set limit.
- When a long job "finishes", confirm how it ended before moving on: exit status, the end of the log (e.g. Ansible's PLAY RECAP), and whether the host was rebooted (`uptime`).
- Copy background task IDs exactly from the tool result; never type one from memory.
- To wait, start a `run_in_background` command or use Monitor with an until loop. Don't chain `sleep` with other commands in the foreground.

## T3 Code browser

- When opening an app in T3 Code's browser, resize your tab to the app's real screen size right away (`preview_resize` freeform), e.g. 1920×1200 for VotingWorks machines (VxCentralScan, VxAdmin), not the default 1280×800 fill.

## VotingWorks build VMs (libvirt)

- To run commands in or copy files to a VM built by vxsuite-build-system, use its `scripts/vm` (`sudo scripts/vm exec <vm> '<cmd>'`, `sudo scripts/vm cp ...`). It goes through the QEMU guest agent, so it works when the VM is offline or has no ssh. Don't hand-roll ssh, serial console or `virsh qemu-agent-command` access. Older checkouts (e.g. release tags) lack it; copy it from `main`.
