---
name: leaving-pr-comments
description: Use whenever leaving comments, review replies, or thread resolutions on GitHub.
---

# Leaving PR Comments

Comments post under the user's account in their voice, so the user approves
each one.

## Approval

- Draft the full Markdown of every comment, reply, review, and resolution and
  show it to the user (`send_to_user` mid-turn in T3 Code), then wait for an
  OK before posting.
- Skip the wait only when the user already gave the wording or an exact rule
  in this conversation (e.g. "reply 'Fixed in <sha>.' to each"). Post exactly
  that.
- Resolve a thread only when the user says to, and only after the reply
  posted.
- For a review of someone else's PR, leave comments in a pending review and
  don't submit it unless told to.

## Style

- No attribution banner, signature, heading, or horizontal rule.
- Lead with the conclusion. Cite the code, check, or reproduction that backs
  it. One to three sentences is usually enough; "Fixed in <sha>." is often
  all a fix needs.
- No canned thanks or status narration. Separate verified facts from
  judgment.
- Check the whole comment, including quotes and attachments, for secrets and
  private details.

## Posting

Preview the final Markdown so quoting and blank lines render as shown. After
posting, verify GitHub returned the comment or review URL.
