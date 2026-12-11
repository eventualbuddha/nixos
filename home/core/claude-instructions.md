# Machine-wide instructions

These are machine-wide preferences and apply in every repo.

## Writing style for comments, commits, and PRs

### Code comments

- Comments should be **rare and brief**, and only for genuinely non-obvious code. Default to no comment; obvious code documents itself.
- JSDoc should be **a single line** in most cases (`/** Returns the decoded ballot. */`). Expand to multiple lines only when a param or edge case really needs it.
- Comments describe the code's **present state**, never its history: no narration of what the code replaced, and no retelling of the bug or investigation that motivated the change.

### Commit messages

- A short subject line plus **a single line of body**. No multi-paragraph narratives, no lists of alternatives considered.
- Always put a blank line between the subject and the body (and before trailers); otherwise git folds the body into the subject.
- Do not hard-wrap the body line; let it soft-wrap.
- Backtick code symbol names (`ImageData`, `getScannerStatus`).
- Follow the repo's existing subject conventions (e.g. `perf(scan): ...`).

### PR descriptions

- PR descriptions are **Brian's to write**, not mine.
- If asked to create a (draft) PR, write **at most a few lines or bullets** and end with an explicit note that he needs to edit it, e.g. `_TODO: edit before review._`
- No section headers, no testing matrices, no exhaustive narratives.
- Do not hard-wrap prose lines in PR bodies — he re-edits them by hand and re-flowing is tedious.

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
