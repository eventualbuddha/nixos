# VMGuard setup — working notes & change journal

**Operator:** brian@voting.works · **Host:** Fedora 44, libvirt/qemu-kvm · **Started:** 2026-07-12
**Source of truth:** `~/Desktop/vmguard-handoff.md`
**Staging/working dir:** `~/Desktop/vmguard-staging/` (this folder)

The goal, threat model, and policy are in the handoff doc; not repeated here. This file
records *what was actually done on this machine*, the deviations from the doc, what still
needs doing, and how to back everything out.

---

## Initial state (captured before any change) → `initial-state/`

- **Networks:** only `default` — NAT (`<forward mode='nat'>`), bridge `virbr0`,
  **`192.168.122.1/24`**, DHCP .2–.254, with a static lease `vxsuite → 192.168.122.120`
  (mac `52:54:00:33:7d:20`).  Snapshot: `net-default.xml`, `net-list.txt`.
- **VM:** `vxsuite` **running**, single NIC on `default` (virtio, mac `52:54:00:33:7d:20`,
  vnet0).  Snapshot: `domain-vxsuite.xml`, `vxsuite-iflist.txt`.
- **Host networking:** LAN `enp191s0` 192.168.86.62, default route via 192.168.86.1;
  `docker0` 172.17.0.0/16 (down).  Snapshot: `host-ip-addr.txt`, `host-ip-route.txt`.
- **VMGuard bits:** none present — no `/opt/vmguard`, `/etc/vmguard`, no `vmguard` user,
  no mitmproxy.  Snapshot: `host-misc.txt`.
- Host reaches the internet normally (example.com → 200).

## Deviations from the handoff doc (important)

1. **Subnet changed `192.168.122.1` → `192.168.124.1`.**  The doc assumes .122.1 is free,
   but the existing `default` network already owns it. Two libvirt nets cannot share an
   IP/subnet, and I deliberately left `default` **untouched** for reversibility. So the
   isolated net `vmguard` uses **`192.168.124.0/24`, host `192.168.124.1`, bridge
   `virbr-guard`**. Every reference (systemd units, guest config) uses .124.1 accordingly.

2. **Addon ported to mitmproxy 12.** Installed mitmproxy is **12.2.3** (doc targets 10/11).
   `ctx.log` **no longer exists in v12** (verified: `hasattr(ctx,'log')==False`) — the doc's
   `github_filter.py` would raise `AttributeError` on *every* request. Fixed to use the
   stdlib `logging` module instead. `--mode regular` / `--mode reverse:URL` syntax is
   unchanged in v12 (verified via `--help`). `inject_anthropic.py` needed no change.

3. **CA is pinned via `--set confdir=/var/lib/vmguard/mitmproxy-conf`** in the units, and
   the CA generated during shakeout (`mitmproxy-conf/`) is copied there by the installer.
   This guarantees the CA the guest trusts == the CA the running service presents.

4. **Anthropic path redesigned for a Pro/Max SUBSCRIPTION — "design B" (major deviation).**
   The user wants to use their existing Pro/Max plan, not pay-per-token API credits. That
   forced a rethink (verified against current Claude Code docs, v2.1.196+):
   - A subscription is **OAuth, not an `sk-ant-` API key**. It cannot be cleanly injected
     host-side: `claude setup-token` produces a 1-year token that is *meant to live as an
     env var on the machine running Claude Code*; proxy-injecting it is undocumented,
     fragile (auth-precedence), and ToS-uncertain. So injection is **out**.
   - **Decision (user-chosen): run Claude Code inside the guest with the subscription
     token living in the guest.** This is the officially-supported headless-subscription
     path. Trade-off, stated honestly: the token is exposed to the (assumed-compromised)
     guest. Blast radius is bounded — inference-only, revocable, plan-capped — unlike a
     stolen API key. The GitHub PAT remains fully host-side.
   - **Because the host no longer injects an Anthropic secret, the whole reverse-proxy
     instance (port 8081 / `inject_anthropic.py`) is deleted.** The guest instead reaches
     Anthropic through the *same* regular proxy on 8080, which **tunnels `api.anthropic.com`
     untouched** via `--ignore-hosts` (no TLS bump ⇒ no cert-pinning risk, and the guest's
     own token never transits the host). Everything else stays bumped, filtered, and
     denied+logged. Guest routes via `HTTPS_PROXY=http://192.168.124.1:8080` (transport
     level — robust regardless of whether subscription-mode honours `ANTHROPIC_BASE_URL`).
   - There is now **one** host secret (GH_PAT) and **one** systemd service (vmguard-github).

5. **Host firewall: opened tcp/8080 in the `libvirt` firewalld zone (discovered during guest
   test).** The `libvirt` zone allows only dhcp/dns/ssh/tftp inbound and rejects the rest, so
   the guest's TCP connect to the proxy at 192.168.124.1:8080 was refused. Fix applied:
   `firewall-cmd --zone=libvirt --add-port=8080/tcp` (runtime + `--permanent`). The proxy
   binds only 192.168.124.1, and the net still has no `<forward>`, so isolation is intact —
   this only lets the guest reach the proxy port on the host. Back-out removes the port.

6. **Guest proxy env must load in NON-login shells too (found during guest test).**
   Symptom: git clone worked but `claude -p` failed "unable to connect to API", and a guest
   `curl https://api.anthropic.com` gave "Could not resolve host" — proof the proxy env was
   NOT active (with the proxy set, the client never resolves; the host does). Cause:
   `/etc/profile.d/vmguard.sh` is sourced only by *login* shells; console/ssh sessions are
   typically non-login. Fix: also source it from `~/.bashrc` (done in guest-setup.sh /
   guest-console-paste.sh). Verified: with `HTTPS_PROXY` set, guest `curl` to
   api.anthropic.com returns **401** through the tunnel (real Anthropic reply) — Anthropic
   path works end-to-end. (git was unaffected because it reads `http.proxy` from git config,
   not the env — which is why it worked while Claude did not.)
   - **fish shells:** fish reads neither `/etc/profile.d/*.sh` nor `.bashrc`. For a guest
     fish user, install `artifacts/vmguard.fish` at `~/.config/fish/conf.d/vmguard.fish`
     (conf.d is sourced by every fish session) and set the token as a fish universal var
     (`set -Ux CLAUDE_CODE_OAUTH_TOKEN …`). GUEST ONLY — never on the host.

7. **Static DHCP reservation added on vmguard: vxsuite → 192.168.124.179** (mac
   ...7d:20), so its IP is stable for the host→guest SSH port-forward (host:2222→VM:22)
   that the cutover broke (it pointed at the old .122.120). Host→guest access does not
   weaken isolation (isolation blocks guest→internet only). The reservation lives in the
   vmguard net config, so back-out removes it along with the network. The 2222 forwarder
   itself is a userspace listener on the host (see below) whose target IP needs updating.
   - **Pre-existing `vx-ssh-forward` systemd socket+service** (host:2222 → VM:22, via
     `systemd-socket-proxyd`) was pointed at the old `192.168.122.120:22` and broke on
     cutover. Fixed by repointing both `/etc/systemd/system/vx-ssh-forward.{socket,service}`
     to `192.168.124.179:22` (sed + daemon-reload + restart). `backout.sh` reverts this to
     `.122.120` when it moves the VM back to the default net. Not a VMGuard component — a
     user forward that our cutover incidentally broke.

8. **api.github.com opened read-only (gh/mason need it).** Added a host branch to
   github_filter.py: GET/HEAD → inject PAT (`Authorization: Bearer`) + log as `APIREAD`;
   any mutating method (POST/PUT/PATCH/DELETE) → denied. Stays inside the exfil model
   (reads pull data in like a clone; write-out via the API stays shut). Blocks gh's GraphQL
   reads (POST /graphql) — revisit with body inspection only if the deny log shows a real
   need. Deployed by copying the addon to /opt/vmguard and restarting vmguard-github.
   For `gh auth status` to report logged-in, the guest needs a *dummy* GH_TOKEN (the proxy
   overwrites the auth header with the real PAT); plain read commands work without it.
   Deny log also revealed other blocked hosts. Decision (user):
   - **Opened read-only (GET/HEAD, no creds):** `api.mason-registry.dev` (neovim mason),
     `downloads.claude.ai` (CC updates), `herdr.dev` — via `READ_ONLY_HOSTS` in the addon.
     These are bumped, so non-system-CA clients need the CA wired in: Claude Code (Node)
     hitting downloads.claude.ai needs `NODE_EXTRA_CA_CERTS=<CA path>` in the guest or the
     bump fails (harmless for the update check, but that's why it'd still error otherwise).
   - **Left blocked:** `mcp-proxy.anthropic.com` (MCP servers — would be an exfil surface),
     `http-intake.logs.us5.datadoghq.com` (datadog telemetry).

9. **gh GraphQL: body-inspected (user-chosen).** gh's main commands POST /graphql; a
   GraphQL request only writes if the document declares a `mutation`, so the addon allows
   POST /graphql when `graphql_is_read_only()` finds no mutation and denies otherwise
   (fail-closed on unparseable/empty/batched-with-mutation). Keeps the write-out boundary
   while letting gh's read commands work. Unit-tested (query/shorthand/named/mutation/
   commented/batch/empty/garbage). Not bulletproof against deliberately obfuscated GraphQL,
   but robust for gh's own traffic.

10. **GitHub release-asset downloads allowed (read-only).** `/{owner}/{repo}/releases/
    download/...` on github.com (GET/HEAD, PAT injected, logged as `RELEASE`) plus the
    `objects.githubusercontent.com` / `release-assets.githubusercontent.com` CDNs they 302
    to (in READ_ONLY_HOSTS). Needed for Mason's registry. NOTE: installing individual Mason
    packages will pull from more hosts (npm/pypi/other release pages) — widen from the deny
    log as they appear; Mason is an inherently open-ended allowlist.

12. **Use Claude Code's NATIVE credential store, not the CLAUDE_CODE_OAUTH_TOKEN env var
    (user call — no security tradeoff).** The env token (from `setup-token`) is inference-
    scoped and can't self-refresh; it worked for `claude -p` but a FULL session 401'd
    ("Invalid authentication credentials · Please run /login") because it conflicts with
    Claude Code's own OAuth store (`~/.claude/.credentials.json` — a team / Max-5x `/login`
    with a refresh token) and lacks `user:mcp_servers` scope. Since the credential lives in
    the guest either way (both mode 600), the env var bought no security — so drop it and let
    Claude Code manage creds: `set -eU CLAUDE_CODE_OAUTH_TOKEN`; `rm ~/.vmguard-claude-token`;
    remove its `.bashrc` line; `claude /login` (code exchange hits the tunneled
    platform.claude.com). Native storage auto-refreshes via platform.claude.com. Same threat
    model. guest-setup.sh / guest-console-paste.sh / vmguard.fish updated to stop provisioning
    the env token and to run `/login` instead.

11. **platform.claude.com tunneled (Claude OAuth refresh — found after it started failing).**
    Claude Code re-mints a short-lived access token at `POST platform.claude.com/v1/oauth/token`;
    that host wasn't allowlisted, so once the initial access token expired, refresh was denied
    and Claude failed (it worked at first only because it had a cached access token). Added
    `platform.claude.com` to `--ignore-hosts` alongside api.anthropic.com (tunnel: no Node-CA
    issue, OAuth exchange stays E2E-encrypted). Deployed by updating the unit + daemon-reload +
    restart. If other Anthropic hosts (e.g. statsig) surface in the deny log and matter, tunnel
    them the same way; statsig/telemetry failures are non-fatal and can stay blocked.

13. **Package managers opened up (read-only): npm, cargo, apt, + circleci reads (2026-07-13).**
    From the deny log: only `registry.npmjs.org` ever reached the gate; **apt and cargo showed
    ZERO log lines**. Root causes differed:
    - **apt**: run under `sudo`, which uses `env_reset` with the proxy `env_keep` line
      **commented out** in /etc/sudoers → apt got no `http(s)_proxy`, tried a direct connection,
      and died on the isolated net without ever hitting the proxy. Fix: give apt its OWN proxy
      config (env-independent) — wrote `/etc/apt/apt.conf.d/00-vmguard-proxy` in the guest with
      `Acquire::http::Proxy` / `Acquire::https::Proxy` → `192.168.124.1:8080`. Then allowlisted
      the guest's apt hosts: `deb.debian.org`, `security.debian.org`, `www.debian.org`,
      `apt.postgresql.org`, `cli.github.com`. (apt integrity is guaranteed by its own gpg
      signatures, so plain-http mirrors are fine; exfil surface is GET-only.)
    - **cargo / npm / pnpm / yarn**: run as the user, so they DO inherit the proxy env and reach
      the gate — they just hit denied hosts. Added `registry.npmjs.org` (npm/pnpm/yarn),
      `index.crates.io` + `static.crates.io` (cargo's default sparse index + downloads).
      Also `nodejs.org` (added 2026-07-14): pnpm's manage-Node feature fetches the release
      index (`/dist/index.json`) and Node tarballs from there — surfaced as 64 retried denies.
      Node CA was already fine: guest has `NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt`
      (the bundle includes mitmproxy.crt), so bumped npm TLS validates. cargo uses the system
      store too; if a bumped fetch ever fails cert validation, set `CARGO_HTTP_CAINFO` to the
      same bundle.
    - **circleci**: added `circleci.com` to READ_ONLY_HOSTS per request (GET/HEAD only). Note
      circleci's GraphQL/`config validate` uses POST, which this GET/HEAD gate blocks — that's
      intended ("allow reads"); widen deliberately if a POST-read need is confirmed.
    All added to `READ_ONLY_HOSTS` in the addon (GET/HEAD only, no creds injected, writes denied).
    Deploy: copy addon to `/opt/vmguard/github_filter.py` + `systemctl restart vmguard-github`.

14. **GraphQL mutations allowed for PRs/issues, scoped to WRITE_ORGS (2026-07-13).**
    `gh pr create` (and `gh issue create`) issue a `POST /graphql` **mutation**, which the
    addon denied wholesale. Enabling them is subtler than git push: a `createPullRequest`
    mutation carries an opaque `repositoryId` node — not `owner/repo` — so the org can't be
    read off the request. Solution, in `graphql_decision()`:
    - **Parse, don't grep.** `_scan_mutation_fields()` is a string/bracket-aware scanner that
      returns the top-level mutation field names. A plain "contains 'mutation'?" check is
      unsafe — an attacker can append a second top-level field after an allowed one
      (`createIssue{...} deleteRepository{...}`) or hide braces/keywords inside string
      literals. Unparseable / keyword-present-but-unparsed bodies fail closed.
    - **Op allowlist**: every top-level field must be in `MUTATION_ALLOW` (PR/issue lifecycle
      — create/update/close/reopen PR & issue, comments, labels, and PR merge +
      enable/disable auto-merge [added 2026-07-14 on request]). Still deliberately excludes
      destructive/broad ops (deleteRepository, ref/branch deletion, org/user/repo settings),
      so even inside votingworks a compromised guest can't nuke a repo or rewrite settings.
    - **Org resolution**: node IDs pulled from `variables` (keys `*Id`/`*Ids`) are resolved
      to their owning org via a DIRECT (un-proxied, `ProxyHandler({})`) `nodes(ids:)` query
      from the host using the PAT — the guest isn't trusted to name the org. Every resolved
      owner must be in `WRITE_ORGS`; any null/unknown/unresolved id → deny. Logged as `WRITE`.
    - Both conditions required (op AND org). *(Owner resolution refined by item 22 — nodes that
      name a person/team rather than a place are skipped instead of denied.)* Unit-tested offline with a mocked resolver
      (10 decision cases + 8 scanner cases, all pass) — reads pass; PR/issue in the two orgs
      allowed; forbidden org, disallowed-op-in-allowed-org, createGist, sneaky-2nd-field,
      mixed-org batch, and unresolvable ids all denied. Adds one blocking ~8s-timeout call
      to api.github.com per mutation (rare; host has direct egress). REST writes (non-GET)
      stay fully denied — gh uses GraphQL for these anyway.

15. **Loopback excluded from the proxy — `NO_PROXY` added (2026-07-17).** The guest set
    `HTTP(S)_PROXY` but no `NO_PROXY`, so proxy-aware clients sent even `localhost`/
    `127.0.0.1`/`::1` traffic to the proxy, where the egress filter's catch-all 403s it as
    "host not on allowlist" (`github_filter.py:308`). The deny was correct — loopback was
    never meant to be egress — but such traffic shouldn't reach the proxy at all. Fix: set
    `NO_PROXY`/`no_proxy` = `localhost,127.0.0.1,::1` alongside the proxy exports in both
    `guest-setup.sh` (/etc/profile.d/vmguard.sh) and `artifacts/vmguard.fish` (conf.d).
    Note: git (uses `http.proxy` from its config) and apt (own `00-vmguard-proxy`) don't
    honor `NO_PROXY`; not an issue unless you point either at a local endpoint.

16. **github.com opened for ALL GET/HEAD reads (2026-07-17).** `curl|sh` / `xh|bash`
    installers (moon: `moonrepo.dev/install/moon.sh`) broke because the addon only
    allow-listed specific github.com *paths* — release downloads via `/releases/download/`
    but NOT the `/releases/latest/download/` convenience URL, and no `/raw/`, `/archive/`,
    or web paths. Rather than keep whacking moles, `request()` now: (a) classifies git
    smart-HTTP FIRST — `git-upload-pack` reads allowed any repo, `git-receive-pack` pushes
    (incl. their GET `info/refs?service=git-receive-pack` advertisement) stay gated to
    `WRITE_ORGS`; then (b) allows ANY GET/HEAD to github.com (PAT injected), denying every
    non-read method. This only widens *reads*, which were already open across GitHub (git
    fetch any repo, api.github.com GET/HEAD, codeload) — the write/exfil surface is
    unchanged. Also added `raw.githubusercontent.com` + `gist.githubusercontent.com` to
    `READ_ONLY_HOSTS` (separate hosts a github.com rule can't cover; deny log showed 10
    hits). Tests extended to 32 cases (release both-shapes, raw, web, clone reads, and the
    push-advertisement/receive-pack deny for non-orgs). Deploy with `just deploy`.

17. **moon `proto::offline` fixed — probe the proxy, not public DNS (2026-07-17).** `moon run`
    aborted with `proto::offline` ("Internet connection required") before ever using the proxy.
    Root cause: moon's online check (`starbase_utils::net::is_offline`, run *before* proto does
    anything) does a **raw TCP connect** to hardcoded public DNS — `1.1.1.1:53`, `1.0.0.1:53`,
    `8.8.8.8:53`, `8.8.4.4:53` + IPv6 — and never honours the proxy env. On the isolated net all
    are `Network is unreachable`, so moon declared itself offline and refused to download/run any
    tool. NOT the same as the earlier `localhost` NO_PROXY issue (item 15): that was Claude Code
    polling loopback; this is moon's connectivity probe.
    - **Fix (guest env): `PROTO_OFFLINE_HOSTS=192.168.124.1:8080`.** proto maps this env var to
      starbase's `custom_hosts` — an *additional* probe target. The check returns "online" on the
      FIRST reachable host, and the guest CAN TCP-connect to the proxy, so the gate passes; real
      downloads still flow through the proxy + its allowlist. Verified with `moon --log trace`:
      after the added host, `starbase_utils::net Online!`, then proto resolved node 20.19.0 and the
      build pipeline proceeded (it even fetched proto's own release from github.com through the gate).
    - **Gotcha:** `PROTO_OFFLINE_OVERRIDE_HOSTS` is NOT a host list — it's a *boolean* that disables
      the defaults. The address goes in `PROTO_OFFLINE_HOSTS`. (Passing the address to the boolean
      var did nothing — confirmed in the trace.) `host:port` only, no `http://` scheme.
    - Added to both env provisioners: `guest-setup.sh` (`/etc/profile.d/vmguard.sh`, as
      `${PROXY#http://}`) and `artifacts/vmguard.fish` (conf.d). Applied live to the running guest's
      copies of both files; a fresh bash/fish shell now exports it. No host/isolation change.

18. **`launch.moonrepo.app` version check allowed — scoped POST (2026-07-17).** Once moon got past
    the offline gate it does `POST launch.moonrepo.app/moon/check_version` (its "newer moon?" ping),
    which the catch-all denied. It's a POST, so it can't ride `READ_ONLY_HOSTS` (GET/HEAD only). Added
    a dedicated branch: host `launch.moonrepo.app` + method POST + exact path `/moon/check_version`
    → allow (no creds, logged READ); any other method/path on that host → deny. Body is just moon's
    own version string ⇒ fixed, tiny exfil surface. Non-fatal either way (moon continues if it's
    denied), but allowed per request. Tests +3 cases (version POST allow; GET and other-path POST
    deny). Deployed (verified 2026-08-04: `/opt/vmguard/github_filter.py` matched `artifacts/`).

19. **GitHub stacked PRs allowed — scoped REST writes (2026-08-04).** `gh` stack commands were
    403ing. Cause: stacked PRs are a **REST** feature, and the addon allowed *no* REST writes on
    api.github.com — only GraphQL mutations (item 14). Deny log showed exactly
    `POST /repos/votingworks/vxsuite/stacks` → "api.github.com write/mutation denied" (the
    matching `GET .../stacks` passed fine, which is why listing worked and creating didn't).
    Per docs there are five endpoints; the two GETs already rode the read rule, so three POSTs
    needed opening: `/stacks` (create), `/stacks/{n}/add`, `/stacks/{n}/unstack`.
    - **Org scoping is easy here** — unlike a GraphQL mutation, whose target hides behind an
      opaque node id (hence item 14's resolver round-trip), owner/repo sit in the URL path that
      GitHub itself routes on. So `STACK_WRITE_RE` reads the org off the path and checks
      `WRITE_ORGS` directly — same shape of gate as the git-push rule, no network call, no
      added latency.
    - **Matched against the RAW path, on purpose.** mitmproxy forwards the raw path upstream but
      `path_components` percent-DECODES, so deciding on the decoded form is a parser differential:
      verified that `/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/stacks` decodes to
      components `['repos','votingworks','vxsuite/../../torvalds/linux','stacks']` — an org check
      on component[1] would pass while GitHub receives a path pointing at torvalds/linux. The
      regex uses only unreserved chars, so it admits no `%` at all and what we authorize is
      byte-for-byte what GitHub gets.
    - Write boundary unchanged in kind: only reorders/annotates PRs in repos the guest can
      already push to and open PRs against. Creates no repos, deletes no refs, changes no
      settings. Non-POST methods on `/stacks*` (PATCH/DELETE) stay denied, as does any subpath
      other than add/unstack. Logged as `WRITE` with `stack: true` for the audit trail.
    - Tests extended to 51 cases (+19: the read shapes, create/add/unstack, second write org,
      case-insensitive org, query string, forbidden org, PATCH/DELETE, unknown subpath,
      `stacksomething` prefix, non-numeric stack id, and both traversal bypasses).
    - **Deploy pending — run `just deploy` (needs sudo).**

    Two things surfaced alongside this and were then fixed — see items 20 and 21.

20. **Post-merge branch cleanup allowed — scoped REST DELETE (2026-08-04).** Seen in the deny log
    at 10:40:52, immediately after an allowed merge mutation:
    `DELETE /repos/votingworks/vxsuite/git/refs/heads/brian%2Fesm-migration-spec` — i.e.
    `gh pr merge --delete-branch`. Ref deletion was excluded wholesale by item 14 as destructive,
    but a stacked-PR workflow hits it after every merge in the stack, so it's now allowed under a
    tight gate mirroring item 19's: `DELETE_REF_RE` + `WRITE_ORGS` check on the path's owner.
    - **Narrowly destructive, and recoverably so:** it drops a branch tip in a repo the guest can
      already force-push; the commits survive in the merged PR and the reflog. `heads/` is baked
      into the pattern, so **tags** (release markers) and every other ref namespace stay
      untouchable, as does every other REST DELETE (repos, releases, ...).
    - **This path can't ban `%` the way item 19 does** — branch names contain slashes and gh
      percent-encodes them (`brian%2Fesm-migration-spec`). So `%2F` is the one escape the charset
      admits, and `_ref_is_plain()` then segment-checks the decoded ref: no empty, `.`, or `..`
      segments. Without that, a tail like `..%2F..%2F..%2Ftorvalds%2Flinux%2F...` could walk back
      up the path and retarget a repo outside `WRITE_ORGS` if GitHub normalizes before routing.
      Git already forbids `.`/`..` ref components, so the check rejects nothing legitimate.
    - Consequence worth knowing: branches with characters outside `[A-Za-z0-9._-]` (e.g. `+`, or
      unicode) fail closed and won't be deletable through the proxy. No conventional branch name
      hits this.
    - Tests now 74 cases (+23 for this rule: the exact encoded-slash shape from the log, literal
      slash, dotted, both write orgs, case-insensitive org; and denies for forbidden org, tags,
      notes, bare `/git/refs`, repo/release DELETE, encoded + literal traversal, `.`/empty
      segments, non-`%2F` escapes, encoded owner/repo, plus 5 direct `_ref_is_plain()` checks).
    - **Deploy pending — same `just deploy` as item 19.**

21. **logrotate for `requests.log` (2026-08-04).** The log had reached **236 MB** — nothing ever
    rotated it — and ~396k of its last 400k lines were the `localhost` deny flood, which buried
    every real deny. Added `artifacts/vmguard-logrotate.conf` → `/etc/logrotate.d/vmguard`.
    - **Plain rename-and-recreate is safe, no `copytruncate`, no service reload:** the addon's
      `_log()` opens the file, appends one record, and closes it for *every* request, so it holds
      no long-lived fd — the next request just opens the fresh file. (`copytruncate` would risk
      dropping records written during the copy, so it's deliberately not used.)
    - **`su vmguard vmguard` is required** — `/var/lib/vmguard` is owned by vmguard, not root, and
      logrotate refuses to rotate inside a non-root-owned directory without it. Verified with
      `logrotate -d`: config parses, and the `su` resolves to uid 967 / gid 963.
    - `daily`, `rotate 30`, `compress`, `dateext`, plus **`maxsize 100M`** — the maxsize is what
      actually caps growth between daily timer runs. Retention is long on purpose: this is the
      audit trail for every allowed WRITE (pushes, PR/issue mutations, stack changes, branch
      deletes), and the JSON is repetitive enough to compress to near nothing.
    - Wired into `install-host.sh` (new step 6) and removed by `backout.sh`. Since the installer
      already ran here, install it standalone: **`just logrotate-install`**, then
      **`just logrotate-now`** to rotate the existing 236 MB file away immediately.
    - Also filtered loopback out of `just denies` / `just denies-since`, alongside the existing
      datadog/mcp-proxy exclusions, so those recipes are usable again. `just log` still shows
      everything raw.
    - **Root cause of the flood itself is still open** — item 15's `NO_PROXY` didn't fully take;
      some client ignores it, or a process predates the fix / came from a shell that never
      re-sourced the env. Rotation contains the symptom; the client still needs chasing.

22. **Adding a PR reviewer allowed — both the GraphQL and the REST route (2026-08-04).** Deny log,
    three lines in four minutes: `POST /graphql` ×2 → "graphql mutation denied (op not allowed or
    org not permitted)" (11:20:49, 11:24:36), then `POST /repos/votingworks/vxsuite/pulls/9045/
    requested_reviewers` (11:24:59) — i.e. the GraphQL path failed, then `gh api`/REST was tried as
    a fallback and failed too. Bodies aren't logged, so the GraphQL op was inferred from the timing
    and from gh's implementation — **inferred WRONG; the real op is `requestReviewsByLogin`, see
    item 24.** The REST line is exact. Both routes are now open, because which one you hit depends
    on whether you use `gh pr` or `gh api`.
    - **GraphQL: `requestreviews` added to `MUTATION_ALLOW`** — but that alone was NOT enough, and
      the second failure mode is the interesting one. `requestReviews` carries `userIds`/`teamIds`
      (the reviewers) alongside `pullRequestId` (the PR). `_collect_node_ids()` scoops up all of
      them, and item 14's resolver required *every* id to resolve to an owning org — a User node
      resolves to no org at all, so `login` came back empty and the whole mutation failed closed.
      Fix: **`PRINCIPAL_TYPES = {User, Bot, Team, Mannequin}`** — node types that name a *who*, not
      a *where*, are recognized and skipped rather than org-resolved.
    - **This does not widen the write boundary.** The mutation's target (Repository / PullRequest /
      Issue / IssueComment / Label) is still resolved and still must be in `WRITE_ORGS`; a typename
      in neither set still fails closed; and a mutation carrying *only* principal ids now resolves
      to an empty owner set, which the caller already treats as a deny. No new fragments were added
      to `_RESOLVE_Q` — principals are classified by the `__typename` it already selects.
    - **Not an exfil channel:** GitHub only accepts review requests for accounts that already have
      access to the repo, so a compromised guest can't request review from an attacker-owned
      account to get eyes on a private PR.
    - **Side effect worth knowing: this also unbroke `--assignee`.** `createIssue`/`updateIssue`
      with `assigneeIds` was hitting the exact same wall (allowed op, unresolvable User id → deny).
      It was never reported, presumably because nobody tried it.
    - **REST: `REVIEWERS_WRITE_RE`** for `POST /repos/{owner}/{repo}/pulls/{n}/requested_reviewers`,
      org-gated off the raw path with the unreserved-only charset — same easy gate and same
      anti-parser-differential reasoning as item 19 (owner/repo sit in the path GitHub routes on, so
      no resolver round-trip and no added latency). Reviewer logins ride in the JSON body and need no
      inspection: they only matter if GitHub accepts them, per the point above. `DELETE` on that path
      (un-request a reviewer) is deliberately left denied — nothing has asked for it, and the deny
      log is where that call should come from. `PATCH /pulls/{n}` and `POST /pulls/{n}/reviews`
      (submitting an actual review) also stay denied.
    - Tests now 101 cases (+27): the exact logged REST shape, both write orgs, case-insensitive org,
      the GET that already worked; denies for forbidden org, DELETE/PATCH, `/reviews`, `/pulls/{n}`
      PATCH, non-numeric PR id, `requested_reviewers_x` prefix, an extra subpath, and both
      traversals. Plus `requestReviews` decision cases (allowed, forbidden org, principals-only →
      deny, unlisted op with the same variable shape → deny) and 7 direct `_resolve_owners()` checks
      driving the real resolver over a stubbed round-trip (target, skips User, skips Team+Bot,
      principals-only → empty, unknown typename → None, null node → None, no ids → None).
    - **Deploy pending — `just deploy` (needs sudo), same as items 19 and 20, all three ship together.**

23. **GraphQL denies now say WHICH op — plus two resolver false-positives fixed (2026-08-04).**
    After item 22 was deployed (service restarted 11:30:37), one deny remained: a single
    `POST /graphql` "mutation denied" at 11:31:40, one second before an *allowed* mutation and
    right after a successful push to `brian/esm-migration-mark`. **The op behind it is still
    unidentified** — and that's the actual problem, so it got fixed first.
    - **The log couldn't name the op.** Every failed mutation logged the same fixed string,
      "op not allowed or org not permitted", with no indication of which. Item 22's op had to be
      inferred from timestamps and gh's source; that guesswork isn't repeatable. `graphql_decision()`
      now returns `(decision, detail)` and the log carries `why` + `ops` + `bad_ops` / `bad_orgs`:
      `op not in allowlist`, `org not permitted`, `no resolvable target org`, `unparseable graphql`,
      … Allowed mutations record `ops`/`orgs` too, which sharpens the WRITE audit trail.
    - **Metadata only, never the body.** Op names and org logins are what you need to decide a
      widen; the body carries PR/issue titles and comment text and this log is kept 30 days.
    - New recipe **`just gql-denies`** groups graphql denies by why/op/org. Pre-existing entries
      show `?` — they were written before the fields existed.
    - **False positive 1: git SHAs.** `_collect_node_ids()` grabbed any variable whose key ends
      in `id` — which catches `expectedHeadOid`, the SHA `gh pr merge` sends to guard against a
      racing push. It went to `nodes(ids:)`, GitHub returned null for it, and `_resolve_owners()`
      correctly read null as "unresolvable id" and denied. So **`gh pr merge` was denied whenever
      it included the race guard**, despite `mergepullrequest` being allowed since item 14 — which
      explains why merge worked in some runs and not others.
    - **False positive 2: `clientMutationId`**, a caller-chosen echo string present in most
      GitHub mutation inputs, was likewise treated as a node id and likewise denied everything
      that carried it. gh leaves it unset, so this bites hand-written `gh api graphql` calls and
      other clients.
    - Fix: `_is_node_id_key()` excludes `clientmutationid` and any `*oid` suffix. **No gate is
      lost** — neither can name a write target, and genuine node-id variables always end in
      `Id`/`Ids`, so the `oid` exclusion can't swallow one.
    - **Whether either false positive was the 11:31:40 deny is unverified.** Both are real and
      both are fixed; the `why` field will settle it on the next occurrence rather than another
      round of inference.
    - Tests now 118 cases (+17): 9 for the deny detail (each `why`, the exact `bad_ops`/`bad_orgs`
      names, clean detail on allow, empty on read), 6 for `_collect_node_ids` (real ids kept; SHA,
      echo string, bare `oid` skipped), and 2 for `gh pr merge` with the SHA guard (allowed org →
      ok, forbidden org → still denied).
    - **Deploy pending — `just deploy`; then reproduce the blocked action and run `just gql-denies`.**

24. **The actual reviewer op: `requestReviewsByLogin` (2026-08-04, from `gh` debug output).**
    Item 22 guessed `requestReviews` from timing; wrong. `gh pr edit 9042 --add-reviewer kofi-q`
    sends:
    ```
    mutation RequestReviewsByLogin($input:RequestReviewsByLoginInput!){requestReviewsByLogin(input: $input){clientMutationId}}
    {"input":{"pullRequestId":"PR_kwDOEaKHaM76r4Ba","userLogins":["kofi-q"],
              "botLogins":[],"teamSlugs":[],"union":false}}
    ```
    → 403 in 404ms (no resolver round-trip: it failed the op allowlist, the very first gate).
    Fix: **`requestreviewsbylogin` added to `MUTATION_ALLOW`**, alongside the node-id form.
    - **This also explains the DENY-then-WRITE pair in the log** (item 23). `gh pr edit` fires two
      mutations: `updatePullRequest` — allowed, and visible returning 200 in the same debug dump —
      and `requestReviewsByLogin`, denied. One command, two log lines, which is why the deny sat
      next to a success.
    - **The `*ByLogin` form needs no new gating, and is arguably the easier one to secure:**
      reviewers arrive as `userLogins`/`botLogins`/`teamSlugs` **strings**, so the only node id in
      the request is `pullRequestId` — exactly the target the org gate wants. `_collect_node_ids()`
      ignores the login lists (their keys end in `logins`/`slugs`, not `ids`), the PR resolves to
      its owning org, and `WRITE_ORGS` decides as usual.
    - **Consequence for item 22's `PRINCIPAL_TYPES` work: it is not what unblocked this.** Since gh
      names reviewers by login, no User/Bot/Team node id is ever resolved on this path. That change
      is still correct and still earns its keep for `createIssue`/`updateIssue` with `assigneeIds`
      (node ids, and previously denied for the same reason) and for the node-id `requestReviews`
      form — but the record should not imply it fixed the reported symptom. The op allowlist entry
      is what fixed it.
    - Tests now 122 cases (+4): the exact document through the scanner, the exact request decided
      (allowed org → ok, forbidden org → deny), and `_collect_node_ids` over the real variables
      returning only the PR id.
    - **Lesson, since this is twice now:** don't widen from an inferred op name. Item 23's `why`/
      `ops` logging exists so the deny log answers this directly — `just gql-denies` after a
      reproduction, or `GH_DEBUG=api` on the guest side as here.
    - **Deploy pending — `just deploy` ships items 19, 20, 22, 23 and 24 together.**

25. **`dl.google.com` opened read-only — Go toolchain tarballs (2026-08-04).** Added to
    `READ_ONLY_HOSTS` on request: GET/HEAD only, no creds injected, every other method denied.
    Matches the deny log exactly — one hit, `GET /go/go1.26.5.linux-amd64.tar.gz` at 12:03:24.
    Same shape as the `nodejs.org` entry (item 13): a toolchain download host, GET-only, so the
    exfil surface is data-in. Integrity note: unlike apt's mirrors, this is not gpg-signed — it's
    a bumped TLS fetch, so the guest trusts the tarball on the strength of our MITM CA plus
    Google's cert as the host validates it. Go's own `GOSUMDB` covers modules, not the toolchain
    tarball, so this is the same trust posture as the Node tarballs already flowing.
    - **Heads-up, deliberately NOT added:** Go *module* fetches don't use this host — they go to
      `proxy.golang.org` and `sum.golang.org` (and `GOPRIVATE` repos direct to github.com, which
      already works). Neither has ever appeared in the deny log, so nothing is added on spec;
      expect them the first time a `go build` resolves dependencies, and widen the same way.
      `google.com` was denied once back on 07-14 and stays denied — unrelated to this.
    - Tests now 127 cases (+5): the tarball GET and HEAD, POST/PUT denied, and a neighbouring
      Google host (`storage.googleapis.com`) confirming the entry doesn't leak past the exact host.

26. **Go modules + `meat.dev` opened read-only (2026-08-04).** Three more `READ_ONLY_HOSTS`
    entries, GET/HEAD only, no creds, all other methods denied:
    - **`proxy.golang.org` + `sum.golang.org`** — the module proxy and the checksum database,
      i.e. what `go build`/`go mod download` actually talk to (item 25's `dl.google.com` only
      serves the toolchain tarball). Worth noting these two **improve** integrity rather than
      trading it away, unlike the toolchain case flagged in item 25: `sum.golang.org` serves
      Merkle-tree checksums signed by Google's key, and `GOSUMDB` verification happens inside the
      Go client, so module contents are cryptographically verified end-to-end *through* our MITM
      bump — the proxy can't tamper with a module undetected. Blocking the sumdb while allowing the
      proxy would have been the worse combination (it pushes people to `GONOSUMDB`/`GOFLAGS` hacks).
    - **`meat.dev`** — requested for a planned install.
    - **All three added on spec: none has ever appeared in the deny log** (checked; zero lines for
      any of them, including the whole log history). That's a deliberate departure from the usual
      "widen from the deny log" rhythm, on request, and it's the reason the exact hostnames are
      worth double-checking if something still fails — a typo'd entry looks identical to a blocked
      host from the guest's side.
    - **Expect follow-on hosts if `meat.dev` is a `curl | sh` installer.** Same caveat as Mason
      (item 10): the script itself will load, but whatever it fetches next — a release asset, a
      CDN, a package registry — is a separate host and will 403 until added. github.com and the
      githubusercontent CDNs are already open, so a GitHub-hosted payload will just work.
    - Entries are **exact hosts, not suffixes**: `cdn.meat.dev` and `golang.org` stay denied. Tests
      cover both, so nobody later assumes subdomains ride along.
    - Tests now 137 cases (+10): module zip/list and a sumdb lookup allowed, POST denied on both
      Go hosts, meat.dev GET/HEAD allowed and POST denied, plus the two subdomain/bare-host denies.
    - **Deploy pending — `just deploy`, now carrying items 19, 20, 22, 23, 24, 25 and 26.**

27. **Addon renamed `github_filter.py` → `egress_filter.py` and restructured (2026-08-04).**
    The name had stopped describing the file: GitHub was the only destination when it was
    written, but by item 26 it also carried npm/cargo/Go/apt/CI/toolchain hosts, moon's
    version-check endpoint, and the deny-all fallback. Renamed, and the class with it
    (`GithubFilter` → `EgressFilter`).
    - **Structure:** four labelled sections — plumbing (logging/deny), GitHub policy, non-GitHub
      policy, handlers+dispatch — with a header comment stating the policy in one paragraph and
      the two editing rules (fail closed; widen from deny-log evidence, not from a guess).
    - **`request()` split into one handler per host family** (`_handle_github_api`,
      `_handle_github_web`, `_handle_codeload`, `_handle_launchpad`, `_handle_read_only`) behind
      an exact-host `HOST_HANDLERS` dict, with `READ_ONLY_HOSTS` as the tier checked after it and
      deny-all last. The old chain of `if host == ...` was 110 lines in one method and buried the
      non-GitHub rules in the middle of the GitHub ones.
    - **New import-time invariant:** a host present in *both* `HOST_HANDLERS` and
      `READ_ONLY_HOSTS` would silently get whichever tier is checked first — a quiet policy
      change. An `assert` on the intersection now catches that at load instead of in production.
    - **The three path-gated REST write families** (stacks, reviewers, branch cleanup) now share
      `_path_write_decision()` for their common tail (org-check the owner from the URL → inject
      PAT + log WRITE, or deny). Same deny strings, same log fields as before.
    - **Behaviour-preserving, and verified rather than asserted:** besides the 137 unit tests
      passing unchanged, every **distinct (host, method, path) in the whole 227 MB request log —
      211 of them** — was replayed through the old and new modules side by side, comparing both
      the allow/deny outcome and whether a credential got injected. **Zero mismatches.** That
      replay is the check worth repeating after any future restructure of this file.
    - **Deploy note: the unit changed too** (`-s /opt/vmguard/egress_filter.py`), so `just deploy`
      now also installs the unit, runs `daemon-reload`, and removes the pre-rename
      `/opt/vmguard/github_filter.py`. Syncing the unit on every deploy is a fix in its own right:
      item 11 needed a hand-edited unit, which is exactly the drift this prevents.
    - Kept as ONE file on purpose. Splitting into a package would mean sys.path games for a
      mitmproxy `-s` script and would break the single-file `install` + `restart` deploy, which
      is worth more than module separation at ~500 lines.

28. **A single IP opened fully — any port, any HTTP verb (2026-08-04, on request).**
    (Address changed to `100.54.242.68` on 2026-08-05; it was `54.162.59.179` as first added.
    The unit tests pin the exact value, so they failed loudly on the swap — working as intended
    for the one entry where a wrong address means an open channel to a stranger.
    **Retired 2026-08-11 — removed from `OPEN_HOSTS` on request, see item 33.** The rest of this
    item is kept as the rationale for the tier itself, which item 33's entries now use.)
    New `OPEN_HOSTS` set + `_handle_open()`. Unlike every other rule in the addon, this one
    allows all methods with arbitrary bodies.
    - **Stated plainly, because the file's whole purpose makes it worth stating: this is an
      unrestricted exfiltration channel.** Everything else here is read-only, credential-free,
      or org-gated precisely so a compromised guest cannot post data out; a host that accepts
      any verb with any body removes that property for that destination. The blast radius is one
      IP — the rest of the policy is untouched — but within it there is no gate at all. Opened
      on request; the operator's call on the operator's own infrastructure.
    - **No credentials are injected, by design and by test.** The GitHub PAT is the host's
      secret and never goes anywhere but GitHub. There's a unit test asserting the request
      headers stay empty for this host, paired with one asserting github.com *does* get the PAT,
      so the first test can't silently become vacuous.
    - **Everything is logged**, reads as `READ` and non-reads as `WRITE`, both tagged
      `open_host: true`. Writes therefore land in `just writes` next to the GitHub audit trail:
      if data ever leaves this way, the log is the only thing that will show it.
    - **Kept in its own set, never folded into `READ_ONLY_HOSTS`**, so reviewing the file shows
      the escape hatch immediately rather than hiding it in a 30-entry list. The import-time
      overlap assert (item 27) now covers all three tiers pairwise — with OPEN_HOSTS in play, an
      accidental duplicate could make a host far more open than the list it appears in suggests.
    - **"Any port" needed no code**: no rule in this file has ever matched on port, so a host
      entry already applies to all of them.
    - **Narrowing later is easy** if the real need is smaller than "everything" — `LAUNCHPAD_PATHS`
      (item 18) is the worked example of host+method+exact-path scoping, and moving this entry to
      that shape would restore the exfil boundary while keeping whatever actually needs to work.
    - Tests now 147 cases (+10): GET/POST/PUT/DELETE/PATCH and a deep path with a query string
      all allowed, a neighbouring address in the same /24 still denied (entries are exact hosts),
      and the two credential assertions above.

29. **PR update allowed — scoped REST PATCH (2026-08-05).** Restacking retargets each PR's base
    branch as the stack is reordered or merged, which is `PATCH /repos/{owner}/{repo}/pulls/{n}`.
    Deny log had it three times today — PRs 9065, 9070, 9054 — all "api.github.com write/mutation
    denied". New `PR_UPDATE_RE`, org-gated off the path like items 19/20/22.
    - **This grants the guest no capability it didn't already have.** `updatePullRequest` has been
      an allowed GraphQL mutation since item 14, and REST PATCH's fields (title, body, state,
      base, maintainer_can_modify) are a strict SUBSET of that mutation's input, which also
      carries assignees, labels, milestone and projects. The log shows both sides on the same
      day: PATCH denied 17:46:59, `ops: ["updatePullRequest"]` allowed 17:51:48. Transport parity,
      not a wider boundary — the third time this pattern has come up (items 19 and 22 were the
      others), because gh reaches for GraphQL and `gh api`/Octokit reach for REST.
    - **Anchored at the PR number** (`/pulls/[0-9]+$`), so no subpath rides along: PATCH on
      `/pulls/{n}/merge`, `/reviews`, `/requested_reviewers` stays denied, as does PATCH on
      `/repos/{o}/{r}` itself, on `/issues/{n}`, and on `/branches/{b}/protection` — the last
      being the one that would matter, since branch protection is the guard rail the org gate
      leans on. Only PATCH was opened; PUT/POST/DELETE on that path are unchanged.
    - **Verified by differential replay, not just unit tests:** every distinct (host, method,
      path) in the request log — 259 of them — run through the pre-change and post-change addon.
      **Exactly 3 decisions changed, all three the blocked PATCH calls.** Nothing else moved.
    - Tests now 164 cases (+18, −1): the three logged shapes, both write orgs, case-insensitive
      org, query string, the GET that already worked; denies for forbidden org, the three
      subpaths, non-numeric id, `/pulls` root, PUT/POST/DELETE, repo/issue/branch-protection
      PATCH, and both traversals. The removed case is the old `rev/pr_body_denied`, which
      asserted this PATCH was denied — it moved rather than vanished, so the reversal is
      deliberate and visible in the diff.

30. **CI artifacts, rustup, proto's install ping, and the design S3 bucket opened (2026-08-05).**
    Cleared four of the standing deny-log entries surfaced while investigating item 29. All
    read-only except the proto ping, none get credentials:
    - **`output.circle-artifacts.com`** — circleci serves build artifacts from a different host
      than `circleci.com` (already open since item 13), so task stderr/stdout logs and failed
      image-snapshot diffs were 403ing.
    - **`static.rust-lang.org`** — rustup channel manifests + toolchain downloads. Note the same
      integrity caveat as item 25's `dl.google.com`: signed by rustup's own detached signatures
      in principle, but as fetched here integrity rests on the bumped TLS plus our CA.
    - **`vxdesign-staging.s3.us-west-1.amazonaws.com`** — presigned election-package downloads
      for the design app. The presigned URL carries its own AWS signature, which we neither add
      nor need. **One exact bucket host only**: bare `s3.amazonaws.com` (which also appears in
      the deny log, probably an SDK region probe) and every other bucket stay denied, with tests
      pinning both — an S3 wildcard would be an allowlist hole big enough to drive anything
      through, since anyone can create a bucket.
    - **`launch.moonrepo.app POST /proto/install_tool`** — added to `LAUNCHPAD_PATHS` beside the
      version check from item 18. Item 18's justification ("body is just moon's version string,
      so the exfil surface is a fixed tiny payload") does NOT transfer unchanged, so the comment
      was rewritten rather than left to cover a second endpoint by implication: install_tool's
      body names the tool and version being installed — small and structured, but not constant,
      and not inspected. The honest bound is "a small POST body to two fixed endpoints on a known
      host". Still exact paths, not prefixes: `/proto/telemetry` and `/proto/install_tool_x` are
      denied, with tests.
    - **`api.ipify.org` and `ifconfig.me` deliberately left blocked** at the operator's direction.
      Both are public-IP echo services; something in the guest wants to know its external
      address. Probably a tool's connectivity check, but "what is my public IP" is also a
      reconnaissance primitive, and in this threat model that's worth identifying before opening.
      Also still blocked, as before: datadog, vercel and `cafe.github.com` telemetry,
      `mcp-proxy.anthropic.com`, and `cdn.agentclientprotocol.com` (never requested).
    - Tests now 176 cases (+12): reads allowed and writes denied on each of the three hosts, the
      bare-S3 and other-bucket denies, install_tool POST allowed with its GET denied, and the two
      path-prefix denies on the launchpad host.

31. **PR merge + review ops, Playwright/Debian-snapshot reads, doc sites, and two audit POSTs
    (2026-08-10).** Swept the deny log since the 2026-08-08 16:23 deploy — 166,974 records, of
    which all but ~70 are noise (see the bottom of this item). What was actually blocking work:
    - **PR merge, all four transports.** At 14:34–14:45 on 08-10 a single merge of
      `votingworks/vxsuite#9099` fell back through every route it had as each one 403'd:
      GraphQL `mergePullRequestsInStack`, GraphQL `mergePullRequestAsync`, REST
      `PUT /pulls/9099/merge`, REST `PUT /pulls/9099/merge-async`. `mergePullRequest` has been
      allowed since item 14, so all four are the **same capability in different shapes** — the
      same transport-parity argument item 29 made for REST `PATCH /pulls/{n}`. Added the two
      mutations to `MUTATION_ALLOW` and a new `MERGE_PR_RE` + `PUT` branch for the REST pair.
      The org gate is untouched and still does the work: `InStack` merges several PRs at once,
      but every id it names must resolve into `WRITE_ORGS` or the whole call is denied.
    - **Caveat on `mergePullRequestsInStack`:** it was denied at the op-allowlist stage, so its
      variables were never resolved and **we do not know what node ids it carries**. If it names
      a stack id rather than `pullRequestIds`, `_resolve_owners` has no fragment for that
      typename and will fail closed — the deny will then read `"why": "no resolvable target
      org", "ops": ["mergePullRequestsInStack"]`, and the fix is one more `... on X` fragment in
      `_RESOLVE_Q`. Left as-is rather than guessing the typename; the log will name it.
    - **`addPullRequestReview`** (`gh pr review`, denied 08-09 18:38) added to `MUTATION_ALLOW`.
      It is a PR-scoped body-text write, the same shape as `addComment`, which item 14 already
      allowed. Its siblings (`submitPullRequestReview`, `addPullRequestReviewComment`) have
      **not** appeared in the log and stay denied — widen from evidence, not from symmetry.
    - **`playwright.download.prss.microsoft.com`** — `cdn.playwright.dev` had been added
      (uncommitted, but already deployed) and was not enough: the CDN 302s the actual browser
      bundles to this host, so `playwright install` still 403'd on the payload. Same
      redirect-target gap as item 30's `output.circle-artifacts.com`.
    - **`snapshot.debian.org`** — date-pinned pool + the `/mr/binary` metadata API, fetched
      while pinning chromium's runtime deps. Same read-only class as `deb.debian.org`.
    - **`npm.jsr.io`** — JSR's npm-compat registry (one `HEAD /` probe). `crates.io` itself was
      also still missing beside the two `*.crates.io` entries; added here.
    - **Seven documentation sites opened on request**: `docs.github.com`, `bugs.debian.org`,
      `tanstack.com`, `lefthook.dev`, `typicode.github.io`, `rust-lang.github.io`,
      `pre-commit.com`. One GET each — no tool depends on them, this is what the agent reads
      while working. Flagged at the time and worth repeating: this is **whack-a-mole by
      construction**, since the next doc site will 403 too. Still exact hosts, so
      `torvalds.github.io` does not ride along on `rust-lang.github.io` (test pins it).
    - **Two dependency-audit POSTs opened on request**, via a new `READ_ONLY_POST_PATHS`
      `{host: {paths}}` dict consulted by `_handle_read_only`: `registry.npmjs.org POST
      /-/npm/v1/security/advisories/bulk` (`npm audit`) and `api.osv.dev POST /v1/querybatch`.
      **This is the widest thing in this item and the comment says so.** Item 18/30's launchpad
      rationale does not transfer at all: those bodies are a version string and a tool name,
      whereas these are large JSON shaped by the guest's own lockfile, and they are not
      inspected. The honest bound is "a JSON body to two fixed endpoints on two known hosts".
      They log as `WRITE` with `post_exception: true`, so they show up in `just writes` rather
      than passing silently. Revoke by deleting the dict entry — that restores GET/HEAD-only.
    - An import-time assert rejects a `READ_ONLY_POST_PATHS` host that isn't in
      `READ_ONLY_HOSTS`, since dispatch would never reach the handler and the entry would be
      dead config.
    - **Deliberately still denied.** `localhost` (165,507 GETs — item 15's `NO_PROXY` noise, and
      the reason `requests.log` is back to 312 MB), datadog (1,404), `cafe.github.com`
      telemetry POSTs (27, as item 30), `mcp-proxy.anthropic.com`, and `clients2.google.com
      /time/1/current?cup2key=…` (8 — Chrome's component-updater time sync, telemetry-adjacent
      and harmless to fail).
    - **One deny worth a human look:** `2026-08-09T18:40:56`, a git push to
      **`theRizwan/recast`** — a personal repo outside `WRITE_ORGS`. The gate stopped it at the
      `info/refs?service=git-receive-pack` advertisement, exactly as designed, but nothing else
      in the log explains why the guest tried. Not widened.
    - Tests now 233 cases (+57).

32. **Google Antigravity: five read-only hosts plus two POST exceptions (2026-08-11).** The
    Antigravity host block had been added read-only and undocumented; the deny log for
    `13:44`–`13:49` on 08-11 shows the install actually walking the whole flow, and two steps of
    it are POSTs that the GET/HEAD tier could never pass:
    - **Reads (already covered, now tested):** `antigravity.google /cli/install.sh`, the CLI's
      update manifest on the `…run.app` host, the tarball from `storage.googleapis.com`, and
      Unleash's `GET /api/client/features`.
    - **`oauth2.googleapis.com POST /token`** — the OAuth code/refresh exchange. Denied twice
      (`13:47:50`, `13:49:38`), and sign-in cannot complete without it. Body is the standard
      small form-encoded grant. Added to `READ_ONLY_POST_PATHS`, so it rides the existing
      mechanism from item 31 rather than a new one, and logs as `WRITE` with
      `post_exception: true`.
    - **`antigravity-unleash.goog POST /api/client/register`** — the flag SDK's one-time
      handshake before it starts polling `/api/client/features`. Small structured body; like
      every entry in that dict it is **not inspected**.
    - **Deliberately still denied:** `antigravity-unleash.goog POST /api/client/metrics` and
      `play.googleapis.com POST /log` (4 denies) — both pure telemetry, nothing stops working
      without them, and a periodic guest-authored POST body is precisely what this gate is for.
      Same call as item 30/31's `cafe.github.com` telemetry. `play.googleapis.com` is therefore
      not in `READ_ONLY_HOSTS` at all.
    - **Worth a second look, not changed here:** `storage.googleapis.com` is a *multi-tenant*
      bucket host, so unlike `vxdesign-staging.s3…` (one bucket, item 27) the entry admits GETs
      to any public GCS bucket, not just `/antigravity-public/…`. Adding it also removed item
      25's `ro/other_google_host` test, which existed to pin that `dl.google.com` did not admit
      neighbouring Google hosts. Narrowing it would mean a path-prefix rule, which no host rule
      in this file has today.
    - Tests now 247 cases (+14).

33. **Antigravity's Code Assist backend opened fully (2026-08-11).** With sign-in working,
    `just denies-since` showed the post-sign-in session bootstrap 403ing:
    `POST /v1internal:{loadCodeAssist,setUserSettings,listExperiments}` on
    **`cloudcode-pa.googleapis.com`** and its **`daily-`** channel (14 + 6 denies), plus
    `www.googleapis.com GET /oauth2/v2/userinfo` (2).
    - **`www.googleapis.com`** added read-only for the userinfo GET. Same multi-tenant caveat as
      item 32's `storage.googleapis.com`, and sharper here: the guest now holds its own Google
      OAuth token, so this entry is only as narrow as that token's scopes. Not credential-free
      in the way the rest of the tier is — we inject nothing, but the guest supplies its own.
    - **The two `cloudcode-pa` hosts went into `OPEN_HOSTS`, not the POST-path dict.** They were
      first added as three exact paths each; that was reverted the same day, on request, to
      avoid the whack-a-mole — those three RPCs are only the bootstrap, and the model-traffic
      RPCs (`:generateContent` & co.) would have 403'd next, followed by whatever the client
      reaches for after that.
    - **What that costs, stated plainly.** This is the agent's *model* backend, so its request
      bodies are prompts — whatever the guest has read — and nothing in this file can tell a
      prompt from an exfil payload. The honest comparison is `api.anthropic.com`, which the
      systemd unit tunnels with `--ignore-hosts` and never even bumps: the same bargain, already
      struck, and this one is at least logged (`open_host: true`, so it lands in `just writes`).
      No credentials are injected, per the rule that the PAT never leaves GitHub — the guest's
      Google token is its own. Narrowing to `:generateContent` & co. remains possible if it ever
      seems worth it.
    - **Still denied on purpose:** `play.googleapis.com POST /log` (3 more) — telemetry, per
      item 32. Opening the two cloudcode hosts did not open `googleapis.com` generally; a test
      pins that.
    - **`100.54.242.68` removed from `OPEN_HOSTS`** on request — no longer needed, so the
      fully-open tier is now exactly the two cloudcode hosts. The item 28 address is denied
      again like any unlisted host, and two tests pin that. The `open/*` tests that covered the
      tier's behaviour were repointed at `cloudcode-pa.googleapis.com`.
    - Tests now 269 cases (+22).

34. **Playwright's driver mirrors and the Google avatar host (2026-08-11, after the item 33
    deploy).** Four more read-only hosts, all plain GETs, all straight off `just denies-since`:
    - **`playwright{,-akamai,-verizon}.azureedge.net`** — `GET /builds/driver/playwright-
      1.57.0-linux.zip`, all three within three seconds as the client walked its mirror list
      until one answered. Item 31 opened `cdn.playwright.dev` and the prss host, but those carry
      the **browser builds**; the **driver** bundle comes from this trio, so `playwright install`
      was still broken in a second, different place. Third time this tool has needed a host that
      the previous fix didn't reveal — see also item 30's `output.circle-artifacts.com`.
      Listing all three mirrors is deliberate: pinning one just moves the 403 to the next
      fallback. Exact hosts, so `someoneelse.azureedge.net` does not ride along (test pins it).
    - **`lh3.googleusercontent.com`** — the signed-in user's Google profile picture, shown in
      Antigravity's UI. Cosmetic, one GET of an opaque avatar id. Sibling CDNs (`lh4…`) are not
      covered; exact host as always.
    - **`play.googleapis.com POST /log` denied 4 more times and stays denied** — telemetry, per
      items 32 and 33. It keeps reappearing in the log because it retries, not because anything
      is broken; the count is expected noise now.
    - Tests now 278 cases (+9).

35. **GitButler CLI (`but`) install (2026-08-12, requested ahead of first use).** Three
    read-only hosts — `gitbutler.com`, `app.gitbutler.com`, `releases.gitbutler.com` — which
    is the *whole* install, not a first guess at it. Unusually for this file, the chain was
    read out of the installer rather than off the deny log, so it is worth recording what it
    actually does. `curl -fsSL https://gitbutler.com/install.sh | sh` is a 124-line bootstrap
    that downloads and `exec`s a Rust binary, and between them they make five GETs:
    1. `gitbutler.com GET /install.sh` — the bootstrap itself.
    2. `app.gitbutler.com GET /installers/info/linux/x86_64` — metadata JSON naming the
       installer binary.
    3. `releases.gitbutler.com GET /installers/latest/linux/x86_64/but-installer` — that binary
       (~1.7 MB, stripped ELF).
    4. `app.gitbutler.com GET /releases` — the release manifest. Its per-platform entries carry
       the minisign signature **inline, base64 in the JSON**, so there is no separate `.sig`
       fetch to allow; the installer verifies with a public key compiled into itself
       (`minisign-verify` is linked in). `/releases/nightly` and `/releases/version/{v}` are the
       same endpoint's other two shapes, and the installed CLI re-reads them to self-update.
    5. `releases.gitbutler.com GET /releases/release/{ver}/linux/x86_64/but` — the ~42 MB
       binary, installed to `~/.local/bin/but`.

    All five are GETs, so the plain read-only tier fits without a single POST exception — no
    `LAUNCHPAD_PATHS`-style carve-out, nothing uninspected leaving the guest. The installer also
    string-matches its own two redirect guards (`https://app.gitbutler.com/*` on the metadata
    hop, `https://releases.gitbutler.com/*` on both downloads) and aborts on anything else, so
    it cannot be steered off these three hosts even if the manifest is tampered with — a second
    lock that happens to agree with our exact-host rule. Exact hosts as always: `docs.` and
    `api.gitbutler.com` are *not* admitted (tests pin both).

    What this deliberately does **not** open, all of it visible in the shipped binary's strings
    and all of it runtime rather than install:
    - **`eu.i.posthog.com` / `us.posthog.com` / `app.posthog.com`** — product telemetry. Same
      call as items 30/32/33: periodic POST with a guest-authored body is exactly what the gate
      exists to stop, and nothing breaks without it. Expect these in the deny log; that is the
      design, not a bug.
    - **`openrouter.ai`, `api.openai.com`** — the CLI's own AI features. Left shut; `but`'s git
      work does not need them, and Claude Code already has `api.anthropic.com` tunnelled.
    - **`www.gravatar.com`** — commit-author avatars, cosmetic.
    - `docs.gitbutler.com` is only *printed* by the installer as a "for more information" line,
      never fetched. If the agent later reads those docs it will 403 like every other doc site
      in item 31, and that is when to add it — from evidence, not now. *(It did, within half an
      hour of the deploy — see item 36.)*
    - GitButler's forge integrations reach `github.com` / `api.github.com` (already gated,
      including the native stacked-PR endpoints from item 29 that 0.22.0 now uses) and
      `gitlab.com` / `api.bitbucket.org` / `id.atlassian.com` (not opened — no need here).
    - `but agent setup`, which the installer offers interactively, writes a local skill file for
      Claude Code/Codex; no host in the binary corresponds to fetching it, so it should need
      nothing new. Watch the log the first time it runs.
    - Tests now 294 cases (+16).

36. **GitButler's docs and blog (2026-08-12, ~30 min after the item 35 deploy).** Two read-only
    hosts off `just denies-since`, both a single GET, both the agent reading while it worked —
    which is the item 31 doc-site tier exactly:
    - **`docs.gitbutler.com`** — `GET /cli-overview`. Item 35 called this one and deliberately
      left it out pending evidence; the evidence took half an hour.
    - **`blog.gitbutler.com`** — `GET /git-worktrees`, logged in the same second as an allowed
      `github.com GET /gitbutlerapp/gitbutler/issues/10677`, so this was one research pass
      spanning three hosts and only the blog 403'd.

    Five `*.gitbutler.com` subdomains are now open and still no wildcard: `api.gitbutler.com`
    stays denied and is pinned by a test, as is `gitbutler.io`. Worth naming the pattern, since
    item 35 predicted this and item 34 said the same thing about Playwright: for any tool the
    agent actually *uses*, the install hosts and the read-while-working hosts arrive as two
    separate rounds of 403s, and opening the first tells you nothing about the second.

    **`eu.i.posthog.com POST /i/v0/e/` denied 6 times and stays denied** — GitButler's product
    telemetry, called in item 35 and unchanged. It is also the only *positive* evidence in the
    log that `but` installed and ran at all: the read-only tier does not log allowed reads
    (`_handle_read_only` returns before `_log`), so a working install leaves no trace on
    `gitbutler.com`/`app.`/`releases.` — absence of denies there is not confirmation, and the
    telemetry retrying is. Worth remembering the next time this tier gets debugged.
    - Tests now 298 cases (+4).

37. **PyPI and uv (2026-08-12, on request after the item 36 deploy).** The deny log showed
    `pypi.org GET /simple/{pillow,python-barcode}/` and `astral.sh GET /uv/install.sh`, and both
    were requested as read-only hosts. **Four** hosts went in, not the two that 403'd, because in
    both cases the host in the log is an index/vanity host and the bytes live somewhere else —
    the item 36 two-rounds pattern, pre-empted this time instead of waited out:
    - **`pypi.org` + `files.pythonhosted.org`** — `pypi.org` serves the `/simple` index and the
      `/pypi/*/json` API, but every wheel and sdist it links to is on `files.pythonhosted.org`
      (checked: the JSON simple-index for `python-barcode` resolves to that host and no other).
      Opening only the index would resolve a version and then 403 the download. Integrity is
      pip's own hashes, the same bargain as the apt mirrors.
    - **`astral.sh` + `releases.astral.sh`** — `astral.sh/uv/install.sh` is a **302** to
      `releases.astral.sh/installers/uv/latest/uv-installer.sh`, so the vanity host alone
      redirects the installer straight into a deny; that hop is not optional. `releases.astral.sh`
      is also the first of two binary mirrors the script walks (line 39 of the installer lists
      them space-separated), the second being `github.com/astral-sh/uv/releases/download/…`,
      already open via the `github.com` read rule — so the download had a working fallback but
      fetching the script at all did not.
    - Still exact hosts: `test.pypi.org`, the bare `pythonhosted.org`, `docs.astral.sh` and
      `upload.pypi.org` are all denied and pinned by tests. That last one is the point of the
      tier — `twine upload` is a POST to `upload.pypi.org/legacy/`, i.e. publishing a package is
      the exact write-out this gate exists to stop, and GET-only forecloses it.
    - **Three more telemetry endpoints denied and staying denied**, per items 30/32/33/36:
      `telemetry.vercel.com POST /api/turborepo/v1/events` (80 hits — turborepo, by far the
      chattiest yet; `turbo.build` is open for docs and that is all it needs),
      `eu.i.posthog.com POST /i/v0/e/` (8, GitButler), and `cafe.github.com POST
      /twirp/clientappsfe.observability.v1.TelemetryAPI/RecordEvents` (7, item 30's).
    - Tests now 314 cases (+16).

38. **`resolveReviewThread`, and the resolver fragment it needed (2026-08-12, on request).**
    "Mark this review conversation resolved." Denied 11 times — ten inside one second at
    17:22:31 plus a retry 23s later, the same fall-back-and-hammer shape as item 31's merge.
    Requested, and an easy yes on its own merits: the mutation's entire input is a thread id and
    nothing else, so unlike `addComment` or `addPullRequestReview` it carries **no
    caller-authored content at all** — it is the narrowest write in `MUTATION_ALLOW`.

    **The catch, and the reason this is a two-line change and not a one-line one:** allowlisting
    the op by itself does not work. `resolveReviewThread` takes a `PullRequestReviewThread` id
    (`PRRT_…`), and `_RESOLVE_Q` had fragments only for Repository / PullRequest / Issue /
    IssueComment / Label. An unrecognized typename resolves to no owner, so `_resolve_owners`
    returns `None` and the call fails closed — the op would sit in `MUTATION_ALLOW` and still be
    denied, logged as `"no resolvable target org"` rather than `"op not in allowlist"`. Verified
    directly: with the node returning only `__typename`, `_resolve_owners` gives `None`. That is
    a genuinely confusing failure to debug, because the deny reason points away from the fix.

    So `... on PullRequestReviewThread{repository{owner{login}}}` went in alongside it
    (`PullRequestReviewThread.repository` is a non-null `Repository`, so the fragment always
    resolves). **This is the first allowed mutation to name a target type outside the original
    five**, which makes it the worked example of a rule that was implicit until now and is now
    commented at `_RESOLVE_Q`: *adding a mutation whose input takes a new kind of node id means
    adding a fragment too.* A test loop pins all six typenames so the pairing can't silently
    drift, and `resolve/review_thread` covers the classification itself.

    The org gate is untouched and does the same work as always: the thread id resolves through
    its repository to an owner, which must be in `WRITE_ORGS`, so this cannot reach a PR outside
    them. `unresolveReviewThread` is deliberately **not** included — nothing has asked for it and
    the deny log is where that call should come from, same reasoning as the un-request-reviewer
    `DELETE` in item 29. A test pins it as still denied, by op, so adding it later is a
    one-word change with a failing test to flip.
    - Tests now 327 cases (+13).

39. **Inline GraphQL node ids — a bypass of the org gate, found by watching item 38 fail
    (2026-08-12).** Item 38 deployed at 17:38:54 and `resolveReviewThread` was tried once more
    at 17:39:23. It got *further* — `"why"` moved from `"op not in allowlist"` to
    `"no resolvable target org"`, so the allowlist entry worked — and still 403'd. The cause turned
    out to be much more interesting than a missing host.

    **`_collect_node_ids` only ever walked `variables`.** But GraphQL lets a caller write
    arguments straight into the document:

        mutation{resolveReviewThread(input:{threadId:"PRRT_kwABC"}){thread{isResolved}}}

    which is what `gh api graphql -f query=...` and any other unparameterized client sends. For
    that body the collector finds nothing, `_resolve_owners(set())` returns `None`, and the call
    fails closed. That is the *functional* half, and it is why item 38 looked complete but wasn't.

    **The security half:** the same blind spot let a mutation pass the org gate while writing
    somewhere it shouldn't. Put a benign id in `variables` and the real target inline —

        query:     mutation{addComment(input:{subjectId:"PR_<other org>",body:"…"}){clientMutationId}}
        variables: {"id":"PR_<a votingworks PR>"}

    — and the gate resolved only the decoy, found `votingworks`, and returned `mutation-ok`. The
    inline target was never resolved and never checked. Verified before changing anything:
    `_collect_node_ids` on that body returns just the decoy. So the promise at the top of the
    GitHub section — *"every node the mutation touches resolves to an org in `WRITE_ORGS`"* — was
    not true for any argument written inline. The blast radius was bounded by the PAT's own
    scope rather than by this file, which is not where the boundary is supposed to live.

    **Fix: `_scan_inline_node_ids`**, a string-aware scan of the document that collects literals
    under an id-shaped key, unioned with the `variables` walk before resolution. Both halves close
    at once — the inline call now resolves and is *checked* rather than merely denied. Design notes:
    - It reuses `_is_node_id_key`, so `clientMutationId` and `*Oid` are skipped exactly as in
      `variables`, and — the point of the key rule — a comment **body** that happens to quote a
      node id is not mistaken for a target. Collecting every string literal instead would have
      denied any comment discussing another repo's PR.
    - The first version was wrong and a test caught it: `labelIds` ends in `"ids"`, not `"id"`,
      so `_is_node_id_key` rejects it — `_collect_node_ids` handles plural keys in a *separate*
      branch, which the scanner initially didn't mirror. Every id in a `labelIds: [...]` list was
      silently dropped. Hence `_is_node_id_list_key`, with `oids` excluded for the same reason
      `oid` is. Anything relying on parallel logic in two places deserves the paired test.
    - Malformed input (unterminated literal) returns `ok=False` and denies, as elsewhere.
    - `n_ids` was added to the `"no resolvable target org"` deny detail: `0` means nothing
      id-shaped was found in the call at all, `>0` means ids were found and the resolver rejected
      them. Those are completely different bugs and were indistinguishable in the log — the same
      motivation as item 23's `why`/`ops`. A count only, never the body.
    - Tests now 345 cases (+18), including the decoy attack in both a singular and a plural shape,
      which are the regression tests for the bypass itself.

40. **`turborepo.dev` (2026-08-12, on request).** One read-only host, one GET: `/schema.json`.
    Turborepo's older domain, still what a `turbo.json` `"$schema"` can point at, so this is a
    functional read (schema resolution) rather than a doc-site read — the same shape as
    `www.schemastore.org`, already open since the initial import. `turbo.build`, the current
    domain, was already listed; nothing about either admits `telemetry.vercel.com`, whose
    `POST /api/turborepo/v1/events` keeps 403ing per item 37 and stays denied. A test pins that
    contrast, so the distinction between "turborepo's schema" and "turborepo's telemetry" is
    recorded rather than re-litigated.
    - Tests now 349 cases (+4).

41. **Review-thread replies, and an audit of every allowed mutation's inputs (2026-08-13, on
    request).** Three capabilities were asked for. **Two of them were already allowed** — and the
    log shows them working, so nothing was needed:
    - `markPullRequestReadyForReview` / `convertPullRequestToDraft`: in `MUTATION_ALLOW` since
      item 14, with **8 and 2 successful `WRITE`s** in `requests.log` and **zero denies ever**.
      `gh pr ready` is not blocked by this gate; if a flip needed a UI click, the cause is
      elsewhere (client, auth, or a stale `gh`).
    - `enablePullRequestAutoMerge` / `disablePullRequestAutoMerge`: also allowed since item 14,
      but **never once attempted** — no log line of any kind. "Set auto-merge and walk away"
      should already work; the first attempt is the thing to watch.
    - Also confirmed while here: `resolveReviewThread` has now succeeded once (`WRITE`), so items
      38 + 39 together actually landed.

    **`addPullRequestReviewThreadReply` was the one genuinely missing** and is now allowed. Body
    text scoped to a thread, the same shape as `addComment`, and it completes the loop the resolve
    mutation started: address a comment → reply "done in `<sha>`" → resolve. Per the question
    asked: **the REST route is _not_ a way around it** — `POST /pulls/{n}/comments/{id}/replies`
    matches no rule in `_handle_github_api`, so it 403s regardless of org, and there are zero
    attempts at it in the log. Two tests pin that, so the answer is recorded rather than
    re-derived. Adding a path regex for transport parity (as items 29/31 did for PR update and
    merge) is a later call if a client ever insists on REST.

    **The audit.** Item 38's lesson — an allowlisted op whose target type has no `_RESOLVE_Q`
    fragment is allowed *and then denied*, reported misleadingly as "no resolvable target org" —
    is a whole class of latent bug, so rather than fix one instance again, every allowed mutation's
    input was checked against the resolver using GitHub's published schema
    (`octokit/graphql-schema`). Three real gaps, all pre-existing:
    - **`PullRequestReview`** — `addPullRequestReviewThreadReply.pullRequestReviewId`, optional,
      set when the reply belongs to a pending review. Would have broken the new op intermittently:
      fine for a plain reply, denied inside a pending review.
    - **`Milestone`** — `milestoneId` on `createIssue`, `updateIssue` **and** `updatePullRequest`,
      all allowed since item 14. Setting a milestone would have failed closed for the last two
      years of this file's life. Nobody hit it, which is exactly why an audit found it and the
      deny log didn't.
    - **`Discussion`** — `labelableId` on `add`/`removeLabelsFromLabelable` accepts one.

    All three have `repository: Repository!`, so all three are one fragment each, same shape as
    the rest. **`Project` / `ProjectV2` are deliberately left out**: they have no `repository`
    field at all, only `owner`, an interface resolving to an Organization or User, so they are not
    repo-scoped and don't fit `repository{owner{login}}`. `projectIds` on those same three
    mutations therefore still fails closed. Opening it is a policy question — does an org-level
    project count as "in `WRITE_ORGS`"? — not a missing line, and nothing has needed it. Tests pin
    both the nine fragments that must be present and the two that must not.

    **`unresolveReviewThread` now has deny-log evidence** (once, 14:35:26), which is the trigger
    item 38 said to wait for. Still not opened — it wasn't part of this request, and the test
    pinning it as denied-by-op is still passing, so it remains a one-word change.
    - Tests now 363 cases (+14).

42. **moshi-hook: install read-only, daemon backend fully open (2026-08-16, on request).** Asked
    for ahead of use: `curl -fsSL https://getmoshi.app/install.sh | sh` then `moshi serve &`.
    The deny log had `getmoshi.app GET /install.sh` twice (08-10 and again 08-16 08:22) and
    **nothing else** — the install never got past its first byte, so the log could not have
    revealed the rest. Read out of the installer and the shipped binary instead, per item 35.
    **Three hosts, in two very different tiers.**

    **Install — `getmoshi.app` + `cdn.getmoshi.app`, read-only.** The whole chain is four GETs:
    `getmoshi.app/install.sh` → `cdn/hook/latest/version.txt` (resolves `v0.2.85`) →
    `cdn/hook/$VERSION/moshi-hook_Linux_x86_64.tar.gz` → `cdn/hook/$VERSION/checksums.txt`.
    GET-only fits exactly; no POST exception, nothing uninspected leaving the guest. The CDN host
    is overridable (`MOSHI_HOOK_CDN`) but defaults to `cdn.getmoshi.app`, which is what the
    entry pins.
    - **Integrity is corruption-only, not tamper-proof**, and worth stating since item 26 made the
      opposite point about `sum.golang.org`: `checksums.txt` is fetched from the *same host* as the
      tarball it checksums, with no signature over it. It catches a truncated download, not a
      malicious CDN. Same posture as `dl.google.com` (item 25) — bumped TLS plus our CA. Verified
      the published sha256 against the actual bytes by hand while reading it; they matched.

    **Daemon — `api.getmoshi.app`, in `OPEN_HOSTS`.** This is the interesting half, and it is the
    first entry in this file whose tier was chosen for a reason other than "how wide is the need".
    - **A read-only entry could not have constrained it.** `moshi serve` reaches the backend as
      `GET wss://api.getmoshi.app/api/v1/hosts/<hostId>/connect` — a **WebSocket**. The upgrade is
      a GET, so `READ_ONLY_HOSTS` would have admitted it, and the entry would have sat in the
      narrowest-looking tier in this file while this addon implements only `request()`: once
      mitmproxy passes the 101, frames flow **both ways, unfiltered and unlogged**. Method-based
      rules cannot gate a WebSocket. So `OPEN_HOSTS` here is not a widening over the read-only
      tier — it is the same access, labelled honestly and with `open_host: true` in the log.
      **Generalise this**: any future tool that opens a persistent socket gets the same treatment
      regardless of what verb its handshake uses. That's now commented at the entry itself.
    - **What crosses it, from the shipped `docs/api.md`.** Outbound: agent events —
      `cwd`, `projectName`, `toolName`, `modelName`, `contextPercent`, and the command text
      (their own worked example is `"message": "rm -rf node_modules"`), plus usage snapshots.
      Inbound: `approval.decision` frames carrying `actionId` + approve/deny.
    - **That inbound direction is the genuinely new thing in this policy.** Every other rule here
      is data-in or gated data-out; this is the first *control* channel pointing inward — a remote
      party's tap on a phone unblocks a tool call inside the guest. It is bounded by the daemon
      only forwarding hooks it raised and only honouring decisions for its own action ids, but
      that is the daemon's logic, not this gate's. Named plainly because the operator chose it
      knowing that, on the operator's own infrastructure — same call, same reasoning, as item 33.
    - Only the handshake lands in `just writes`; frame traffic after it is invisible here by
      construction. Do not read a quiet log as a quiet channel for this host.

    **Not opened, and worth knowing before first run:**
    - **The installer runs the binary immediately** (`moshi-hook set --first-run`, unless
      `MOSHI_HOOK_SKIP_FIRST_RUN=1`), and the script's own comment says the two options are
      *"always-on-discovery + usage-collection, both on"*. Usage sync is `POST /hosts/:id/usage`
      on the now-open host, so it is allowed — it does not need a separate decision, but nothing
      in this file will stop it either. Set the env var if that isn't wanted.
    - **`moshi install` writes hook configs into the guest's agents** (Claude Code, Codex,
      Antigravity, Gemini CLI, Cursor, Kimi and more per `docs/usage.md`). That is a guest-side
      config change, outside this gate entirely, but it is how agent events start flowing.
    - **`moshi host setup` adds an SSH public key to the guest's `authorized_keys`** and prints a
      QR to claim it. Inbound access, so the egress filter has no view of it; the isolated net has
      no route in either, so a phone can only reach the guest via the existing host:2222 forward
      (item 7). The docs' own warning applies — treat that QR as a bearer token.
    - **Other backends in the binary's strings, all left denied**: `api.openai.com`,
      `chatgpt.com` / `chat.openai.com`, `api.kimi.com`, `cli-chat-proxy.grok.com`, `go.dev`.
      These are per-agent integrations for agents not in use here. `cloudcode-pa.googleapis.com`
      (already open, item 33) and `api.anthropic.com` (tunnelled in the unit) also appear.
    - The daemon's localhost listeners — gateway plus the `moshi diff` viewer on `24543` — are
      loopback and covered by item 15's `NO_PROXY`; they should never reach the proxy.
    - Tests now 379 cases (+16): the four install GETs, HEAD, no-creds and POST denies on both
      install hosts; the WS handshake and four HTTP shapes allowed on the api host with its own
      no-creds assertion; and `moshi.app` / `ws.getmoshi.app` pinned denied so neither tier leaks
      to a neighbour.
    - **Deploy pending — `just deploy` (needs sudo).**

43. **CircleCI job retry — the second host-side credential (2026-08-16, on request).** The ask:
    let the guest retry a failed CI job, with an injected credential like GitHub's PAT, and
    **nothing else**. That lands as one endpoint — `POST /api/v2/workflow/{uuid}/rerun` — and it
    is the first time anything but GitHub gets a credential from this gate, so the reasoning is
    written out in full at section 3a of the addon as well as here.

    **No deny-log evidence exists for this, and none could.** `circleci.com` has been allowed
    read-only since item 13, and `_handle_read_only` doesn't log allowed reads — so the only
    circleci lines in the whole log are three pre-allowlist denies from 2026-07-13
    (`GET /api/v2/project/gh/votingworks/vxsuite/pipeline?branch=…`, the shape the agent uses to
    find a run). Designed off the published API instead, like items 35 and 42.

    **Reads did not change, and take no token.** vxsuite is a public project, so its
    pipeline/workflow/job/test endpoints answer unauthenticated; the token is injected on the
    rerun POST only. `circleci.com` did have to *leave* `READ_ONLY_HOSTS` for its own handler —
    not to widen reads, but because `READ_ONLY_POST_PATHS` matches exact paths and this one
    carries a uuid — so the import-time overlap assertion stays satisfied. GET/HEAD behaviour is
    byte-for-byte what the read-only tier gave.

    **Three gates on the write, all of which must pass:**
    - **Path.** `CIRCLE_RERUN_RE` matches the rerun endpoint and nothing else, against the RAW
      path with a hex/dash-only uuid charset — no `%`, so no percent-decoding differential can
      move the target (same reasoning as `STACK_WRITE_RE`, item 19).
    - **Body.** Only the documented rerun fields, correctly typed: `from_failed`, `jobs` (a
      non-empty list of job uuids), `sparse_tree`. This is the **first write in this file whose
      body is fully validated** — `LAUNCHPAD_PATHS` (item 18) and `READ_ONLY_POST_PATHS` (item 31)
      both let guest-authored bytes out uninspected; this one lets out flags and uuids, so it adds
      no exfil surface at all. `enable_ssh` is documented by CircleCI and deliberately **not**
      accepted: it starts the rerun with an SSH session on the job container, which is a debug
      shell on someone else's infrastructure rather than a retry, and it is mutually exclusive
      with `from_failed` so no retry needs it.
    - **Org.** A workflow id is an opaque uuid — the same problem as a GraphQL node id, and it
      gets the same answer: the **host** asks CircleCI `GET /api/v2/workflow/{id}`, reads
      `project_slug` (`gh/votingworks/vxsuite`), and checks the org against
      `CIRCLE_RERUN_ORGS`, which is `WRITE_ORGS`. The guest never names its own target. Any
      failure — unknown id, timeout, junk slug — is a deny. The newer `circleci/<org-uuid>/
      <project-uuid>` slug form parses and then fails the check, because a uuid is not a login;
      that's the right outcome rather than a bug to fix.

    **Status is logged, not gated** (your call, and I agree with it): rerunning a green workflow
    is the same capability — re-running a flaky job to confirm it — and a status gate would also
    race, since the workflow can finish between the resolve and the rerun. `wf_status` goes in
    the WRITE record so `just writes` shows what was retried and in what state.

    **Be clear about what a rerun is.** It re-executes that workflow's config against the commit
    it already ran on: not a way to run new code — the guest can only rerun what someone already
    pushed — but it does spend CI time and it restarts jobs that have the project's own secrets
    in their environment. Scoping it to `WRITE_ORGS`, the repos the guest can already push to, is
    what keeps that inside the boundary item 14 already drew.

    **The token is account-wide, and that is not fixable.** CircleCI does not accept
    project-scoped tokens on API v2 at all, so `CIRCLE_TOKEN` must be a *personal* API token with
    full read/write everywhere the account reaches. Unlike a fine-grained GitHub PAT there is no
    way to scope the credential itself — the addon is the entire narrowing, which is exactly why
    the path/body/org gates above are as tight as they are.

    **Missing token = a per-request deny, not a dead gate.** `GH_PAT` is read with `os.environ[…]`
    and crashes the addon at import if absent; `CIRCLE_TOKEN` is read with `.get()` and, when
    unset, denies just the rerun (`"no CIRCLE_TOKEN configured host-side"`) while everything else
    keeps working. A CI convenience must not be able to take the whole gate — and therefore the
    guest's entire network — down.

    **Deliberately not opened** (the deny log is where these decisions should come from):
    workflow `cancel` and `approve`, `POST /project/{slug}/pipeline` (trigger a *new* build, which
    is more than a retry), env vars, contexts, checkout keys, project settings, the deprecated
    v1.1 `…/{build}/retry`, `app.circleci.com` (the SPA; the workflow uuid is already readable
    from the GitHub check-run URL), and `circleci-tasks-prod.s3.us-east-1.amazonaws.com`, which
    shows up in the log serving snapshot diffs and is a separate question from this one.
    (That last one was asked and answered separately — **opened read-only in item 51**; and
    `app.circleci.com` is now **read-only in item 52** — reads only, still no rerun, still no
    token.)

    - Tests now 440 cases (+61): the read tier unchanged and uncredentialed; every allowed rerun
      shape; the org gate against votingworks/eventualbuddha/torvalds and all four malformed
      slugs; eleven body rejections including both `enable_ssh` shapes and a smuggled blob in
      `jobs`; every neighbouring API endpoint and every other method on the rerun path denied;
      and a two-way credential assertion — no PAT on circleci.com, no `Circle-Token` on GitHub or
      on the open hosts.
    - `secrets.env.template` gains an **optional** `CIRCLE_TOKEN` line (delete it to opt out),
      `just preflight` reports whether it's set, and there is a new **`just secrets`** recipe:
      `just deploy` syncs the addon and unit but *not* credentials, so a new or rotated secret
      needs `install` + a restart, which is what that recipe does.
    - **Deploy pending — `just secrets` then `just deploy` (both need sudo).** In that order:
      the addon denies reruns until the token is in `/etc/vmguard/secrets.env`.

44. **`cdimage.debian.org` and `http.us.debian.org` opened read-only (2026-08-18, on request).**
    Two more entries in the plain GET/HEAD tier, next to the Debian mirrors already there. No
    deny-log evidence for either — `grep debian requests.log` returns nothing for these hosts —
    so this is an ahead-of-first-use request, the same call as `meat.dev` (item 26), GitButler
    (item 35) and moshi's installer (item 42), and it costs nothing to revoke: delete the line.
    - **`cdimage.debian.org`** — installer and live ISO images, plus the `SHA256SUMS`/`SHA512SUMS`
      files and their `.sign` detached signatures that a verified download also fetches. Large
      GETs and nothing else. Integrity is the same story as the pool mirrors: the checksum file
      is signed, so the gate never has to vouch for the bytes it passes.
    - **`http.us.debian.org`** — the older US apt mirror redirector, still what a stock
      `sources.list` can name. `deb.debian.org`, the modern CDN, has been listed since the
      initial import; this is the other name for the same job.

    Two things worth recording rather than re-deriving:
    - **Plain HTTP needs no extra rule.** `http.us.debian.org` is reached over port 80, and no
      rule in this file has ever matched on port or scheme — a host entry applies to every port,
      which is the same fact the `OPEN_HOSTS` port note records. apt's own gpg signatures are
      what provide integrity, exactly as for the https mirrors, so unencrypted transport changes
      nothing about what this gate is protecting.
    - ~~**Neither needs a second host entry.** Both reach their actual mirrors through DNS, not an
      HTTP redirect, so the `Host` header stays put.~~ **Half of this was wrong — see item 45.**
      It holds for `http.us.debian.org` (verified: 200 direct on `Release`, `InRelease` and a pool
      listing). It is false for `cdimage.debian.org`, which 302s every ISO onto a separate mirror
      host, exactly like `cdn.playwright.dev` (item 31) and `astral.sh` (item 37). The claim was
      never checked against the deny log — it was checked against `~/.local/state/vmguard/`, the
      addon's *default* path, while the deployed unit writes `/var/lib/vmguard/requests.log`. The
      empty grep read as "no evidence" when it was really "wrong file". **Grep
      `/var/lib/vmguard/requests.log`.**

    Still exact hosts, as everywhere in this tier: `ftp.us.debian.org`, `http.de.debian.org`,
    `cdimage.debian.net` and bare `debian.org` are all denied, and tests pin each of those so the
    "not a suffix match" property is recorded and not just believed.
    - Tests: both hosts' read shapes (ISO, live image, checksums, `.sign`, HEAD, and apt's
      `InRelease`/`Packages.xz`/pool `.deb`), POST and PUT denied on both, no credentials
      injected on either, and the four neighbouring-host denies above.
    - **Deploy pending — `just deploy` (needs sudo).** No secrets change, so `just secrets` is
      not needed this time; until the addon is synced both hosts still 403.

45. **The `cdimage.debian.org` ISO redirect chain — nine more read-only hosts (2026-08-18).**
    Item 44 opened `cdimage.debian.org` and an ISO download still 403'd, on
    `laotzu.ftp.acc.umu.se`. Item 44's "no HTTP redirect" claim was wrong (corrected above); the
    chain was then traced with `curl` and against the real deny log rather than assumed.

    **What actually happens.** `cdimage.debian.org` serves the *small* files itself — `SHA256SUMS`,
    `SHA512SUMS`, `.sign` — and 302s every actual ISO onto a mirror backend. That split is why
    item 44 looked like it worked: the checksum fetch at 16:54 succeeded in shape, and only the
    image fetch at 17:19 revealed the redirect. `get.debian.org` is the same site under a second
    name (both are CNAMEs to `mirror.accum.se`) and redirects the same way on an `/images/` path.

    **The pool is bounded, and not by guesswork.** The backends are all one operator — ACC Umeå,
    Debian's primary cdimage host, everything in `194.71.11.0/24`. A single TLS cert
    (`CN=mirror.accum.se`) carries every backend name *plus* both front doors, which is the
    operator's own statement of what it serves, so the list is closed by the cert rather than
    discovered one 403 at a time. That is the difference between this and the doc sites of item 31,
    which are whack-a-mole by nature. All nine are now open, read-only:
    `get.debian.org`, `ftp.acc.umu.se`, and `laotzu` / `gemmei` / `chuangtzu` / `saimei` /
    `hammurabi` / `napoleon` / `tutankhamon`, each `.ftp.acc.umu.se`.

    Two observed properties worth recording, because listing fewer hosts would fail *intermittently*
    — the worst way for this gate to fail:
    - **They rotate per FILE, not per request.** The same ISO redirects to the same backend every
      time (12 probes of the netinst → `laotzu` 12/12), but a *different* ISO goes elsewhere
      (DVD-1 → `gemmei` 8/8). So "it worked for the netinst" predicts nothing about the DVD.
    - **They are not layered into fronts and backends.** `laotzu`/`gemmei`/`chuangtzu` answer 200,
      while `ftp.acc.umu.se`, `saimei`, `hammurabi`, `napoleon` and `tutankhamon` 302 *again* into
      the pool. A download can therefore pass through any of them.

    **Deliberately NOT opened**, though they sit in the deny log beside these:
    - `mirrors.kernel.org` and `mirror.us.leaseweb.net` — these are **not in the redirect chain**.
      The 16:55 cluster is Debian's published mirror *list* being tried by hand after `cdimage`
      403'd. Opening them means opening arbitrary third-party mirrors on no evidence anything
      needs them; the chain above is what the tooling actually follows.
    - `cloud.debian.org` — on the *same* ACC cert and denied at 16:55:55, but it serves the qcow2
      cloud images, a different artifact and a separate ask. Pinned as denied by a test so "it was
      on the cert" never becomes the reason it quietly rode along. Say the word if that image is
      wanted; it is a one-line change.
    - `votingworks-apt-snapshots.s3.us-west-2.amazonaws.com`, denied at 16:56:54 in the same
      session — unrelated to Debian upstream, and an S3 bucket rather than a mirror, so it is its
      own decision. Not opened.
    - Tests now 479 cases (+40 across items 44 and 45): every backend allowed for GET/HEAD
      including the `/mirror/`-prefixed path shape from the log, POST/PUT denied on each, no
      credentials injected, and explicit denies pinning `mirrors.kernel.org`,
      `mirror.us.leaseweb.net`, `cloud.debian.org`, the `.ftp.ac2.se` alias names on the same
      cert, `mirror.accum.se`, bare `acc.umu.se`, and an unlisted ACC sibling (`caesar`).
    - **Deploy pending — `just deploy` (needs sudo)**, still the only step; nothing here touches
      secrets.

46. **Nix opened read-only — four hosts, install through package pulls (2026-08-28, on request).**
    Deny-log evidence for the first step, and only the first step:
    `{"ts": "2026-08-28T15:53:43", "kind": "DENY", "host": "nixos.org", "method": "GET",
    "path": "/nix/install", "reason": "host not on allowlist"}` — a single 403 on
    `curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install | sh -s -- --daemon`,
    the very first request the ask makes.

    Opening `nixos.org` alone would have got a script and then failed on the next hop, the item
    37 / item 45 shape all over again. So rather than discover the rest one 403 at a time, the
    chain was walked end to end from the host first, and then the installer's own source was
    read: `install-multi-user` and `install-systemd-multi-user.sh` were unpacked from the
    tarball and grepped for every URL they contain. That is a **closed** list — the installer is
    a shell script, so what it fetches is exactly what is written in it — which is why this went
    in as four hosts at once and not as a first guess:

    - **`nixos.org`** — the entry point and nothing else. `/nix/install` is a 302 to
      `releases.nixos.org/nix/nix-2.35.2/install`; nothing else there is needed.
    - **`releases.nixos.org`** — everything that is actually downloaded: that install script, the
      27 MB binary tarball (`nix-2.35.2-x86_64-linux.tar.xz`) it fetches next, and every channel
      snapshot's `nixexprs.tar.xz`.
    - **`channels.nixos.org`** — the channel redirector. `/nixpkgs-unstable` 302s to a pinned
      `releases.nixos.org/nixpkgs/nixpkgs-26.11pre…` snapshot. **This one is load-bearing for the
      install, not just for later use:** `install-multi-user` line 718 writes
      `https://channels.nixos.org/nixpkgs-unstable nixpkgs` into `~/.nix-channels` and then runs
      `nix-channel --update nixpkgs` as its final step, so without it the install fails at the
      finish line. It also serves `/flake-registry.json`, which bare flake refs resolve through.
    - **`cache.nixos.org`** — the binary cache, i.e. the "pull and install packages" half:
      `/nix-cache-info`, `<hash>.narinfo`, `/nar/*.nar.zst`. Verified to serve directly (Fastly
      over S3, `server: AmazonS3`, no `Location` anywhere), so unlike cdimage there is no second
      tier of mirror hosts hiding behind it.

    **Why the read-only tier is the right fit, and not a compromise.** Nix's fetch path is GETs
    and HEADs — no POST anywhere in it. The one write nix knows how to make is `nix copy --to`,
    which PUTs store paths *out* to a cache, and a read-only entry is exactly what refuses it. So
    this is one of the rare additions where the tier is not just the narrowest available but
    genuinely the shape of the tool. A test pins the PUT-to-`cache.nixos.org` deny so that stays
    true.

    **Integrity is nix's own**, the apt/ISO story again: the install script carries the tarball's
    sha256 inline (`hash=0c3960a9…`, checked against the download — it matches), and every
    narinfo is signed `cache.nixos.org-1:` and verified against the key in nix's config. The gate
    vouches for none of the bytes it passes.

    **Flake refs need nothing new.** `github:NixOS/nixpkgs` resolves through `api.github.com` and
    downloads from `codeload.github.com`, both of which have been open to reads on any repo since
    the initial import.

    **Deliberately NOT opened**, each its own ask: `search.nixos.org`, `nixos.wiki` and `nix.dev`
    (doc sites — item 31's rule is to add them when one actually 403s, not ahead of it), any
    `*.cachix.org` (third-party binary caches, whose contents arbitrary people upload; the
    signature check does not make the *host* choice for you), and `install.determinate.systems`
    (a different installer than the one that was asked for). All five are pinned as denies.

    **Two guest-side gotchas that this file cannot fix, and that will look like proxy failures.**
    Both are the `NODE_EXTRA_CA_CERTS` problem from the `downloads.claude.ai` comment, wearing a
    different hat: these hosts are *bumped*, so anything that does not trust the MITM CA fails
    TLS no matter what the allowlist says.
    - **Nix ships its own CA bundle and pins it.** `setup_default_profile` in `install-multi-user`
      checks `NIX_SSL_CERT_FILE`; if it is unset — which it is on a stock Debian guest — it
      installs nix's `cacert` and exports
      `NIX_SSL_CERT_FILE=/nix/var/nix/profiles/default/etc/ssl/certs/ca-bundle.crt`. That bundle
      does **not** contain the MITM CA, so the installer's own closing `nix-channel --update`,
      and everything after it, fails verification. Fix: `export
      NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt` (the Debian bundle `guest-setup.sh`
      put the CA into) *before* running the installer — set and existing and outside the store,
      it takes all three branches of that check and is left alone.
    - **The daemon is a separate process with a separate environment.** Multi-user nix does its
      fetching in `nix-daemon`, under systemd, which inherits nothing from the shell. The proxy
      half of this is already handled: `install-systemd-multi-user.sh` reads `https_proxy` /
      `HTTPS_PROXY` / etc. out of the installing shell and writes them into
      `/etc/systemd/system/nix-daemon.service.d/override.conf`, and the guest exports those from
      `/etc/profile.d/vmguard.sh` — so run the installer from a normal login shell and the daemon
      gets the proxy for free. It does **not** propagate the cert file, so add
      `ssl-cert-file = /etc/ssl/certs/ca-certificates.crt` to `/etc/nix/nix.conf` (the daemon
      reads it) or set it in that same override.

    - Tests now 500 cases (+21): the install chain host by host, the channel redirect and
      `flake-registry.json`, all three binary-cache request shapes plus a HEAD, POST/PUT denied on
      each of the four hosts, no credentials injected, and the five denies above.
    - **Deploy: `./apply.sh` from the flake root** (`sudo nixos-rebuild switch --flake .#work`).
      NOT `just deploy` — that recipe is Fedora-era and dead on this machine (see the note under
      "Running it" below). The addon is staged into the store by `vmguard.nix`, so editing this
      repo changes its store path, which changes the unit's `ExecStart`, which changes the unit
      file, which makes the switch restart `vmguard-github`. Nothing else to do; no secrets
      change, and `/etc/vmguard/secrets.env` is untouched by a switch either way. Verify with
      `systemctl show vmguard-github -p ExecStart --value` — the `egress_filter.py` store hash
      should be the one `nix eval` prints for the new build.

47. **`unofficial-builds.nodejs.org` opened read-only — vite-plus's node runtimes
    (2026-08-29, on request).** One host, whole-host rather than path-scoped. This is where
    `vp env install <ver>` gets node from, and a single install walks three paths:
    `/download/release/index.json` (the version list vp caches),
    `/download/release/v<v>/SHASUMS256.txt`, and
    `/download/release/v<v>/node-v<v>-linux-x64-musl.tar.{gz,xz}`. Pinning those would be a
    version-shaped moving target for no gain — the host serves nothing but node builds — so
    the entry is the plain read-only tier, GET/HEAD, no creds.

    **Checked rather than assumed, twice over.**
    - *That vp uses this host at all.* The etag cached in
      `~/.local/share/vite-plus/js_runtime/node/index_cache.json` is `"6a8f6eb2-1b85b"`,
      byte-exact with this host's `index.json` (112731 B, `1b85b` hex). `nodejs.org/dist/index.json`
      is 329756 B with a completely different etag shape. So the fetch really is here and not
      to the already-open `nodejs.org`.
    - *That no second host hides behind it.* All three paths answer 200 directly from nginx
      with no `Location`. Unlike `cdimage.debian.org` (item 45) or `astral.sh` (item 37),
      there is no redirect chain to discover later.

    **The integrity story is weaker than anything else in this tier, and that is the real
    cost.** For the apt mirrors and the Debian ISOs the gate can be indifferent to the bytes
    because a signature covers them. Not here: `SHASUMS256.txt` has **no detached signature**
    — `/download/release/v26.7.0/SHASUMS256.txt.sig` and `.asc` are both 404, where
    `nodejs.org/dist/v26.7.0/SHASUMS256.txt.sig` is a 200. The checksum file and the tarball
    it describes come from the same host over the same TLS connection, so that connection is
    the only thing vouching for either. These are "unofficial builds" in the literal sense.
    Opened anyway, deliberately: musl node is what a Debian guest's vp needs, and this is the
    only place it is published.

    **Why the guest needs musl node at all**, since this is the second half of a story that
    started on the host. vite-plus was in `home/core` and therefore on judy and work too,
    where it broke the profile build outright — its argv[0] proxies (`node`, `npm`, `npx`,
    `corepack`) collide with nodejs from `home/toolchains.nix`. Resolving that collision in
    vp's favour turned out to be impossible on NixOS: every runtime it installs is a musl
    build (`interpreter /lib/ld-musl-x86_64.so.1`), there is no musl loader on NixOS,
    `programs.nix-ld` shims only the *glibc* loader, and supplying the musl loader by hand
    just moves the error to a missing musl `libstdc++.so.6`. So vp is now vxdev-only
    (`home/vite-plus.nix`) — Debian can run these binaries. This rule exists for that guest.

    Nothing new needed for pnpm: vp pulls `@pnpm/exe` from `registry.npmjs.org`, open since
    the initial import.

    - Tests now 483 cases (+12): the three install shapes plus HEAD, an unseen path under the
      same host (the point of a whole-host entry), POST/PUT denied, no credentials injected,
      and exact-host denies pinning `unofficial-builds.org` and `builds.nodejs.org` while
      `nodejs.org` itself stays allowed.
    - **Deploy: `./apply.sh`** from the flake root, as item 46 records.

48. **Five hosts opened read-only from a deny-log sweep (2026-09-03).** A full pass over
    `requests.log` plus its 8 rotated archives (2026-08-26 → 2026-09-03), which is the first
    review since the NixOS port. 9298 denies total; dropping the two the README already
    filters as deliberate noise (5111 datadog, 34 mcp-proxy) leaves 4153, of which 4055 were
    one telemetry endpoint (item 50) and 98 everything else. Of those 98:
    - **Already fixed, and worth recording so the next sweep does not re-open them.**
      `nixos.org` (1 deny, 08-28) and `unofficial-builds.nodejs.org` (12, 08-29) both predate
      the commits that allowlisted them the same week (items 46 and 47). A deny-log entry is
      evidence of a gap *at that timestamp*, not of a gap now — check the date against the
      rule's commit before acting on it.
    - **Left blocked, deliberately.** `example.com` (4) is the connectivity smoke test that is
      *supposed* to 403 — it is how you tell the gate is up. `api.anthropic.com` (44, all
      08-27..08-30, nothing since) should never reach this addon at all: the unit tunnels it
      with `--ignore-hosts '^api\.anthropic\.com:443$'`, so anything that lands here arrived on
      some other port. Two paths, `/api/event_logging/v2/batch` and `/v1/environments/bridge`,
      both telemetry-shaped. It stopped on its own; if it comes back the fix is the unit's
      ignore-hosts pattern, not a READ_ONLY_HOSTS entry, which would bump TLS on the one host
      whose whole point is that it is not bumped.
    - **Opened**, all in `READ_ONLY_HOSTS` (GET/HEAD, no creds):
      - `cdn.agentclientprotocol.com` — `GET /registry/v1/latest/registry.json`, the ACP tool
        registry. 11 denies across three days and *still recurring*, which is what separates it
        from the one-shot entries below: something refetches it on a timer and keeps failing.
      - `claude.ai` — `GET /install.sh` (4). **This reverses a deliberate decision**: the
        storage.googleapis.com comment recorded leaving claude.ai shut so the documented
        `curl claude.ai/install.sh` one-liner would 403 and push you to `claude install`
        instead. Reopened on request, because the one-liner is what the docs actually say and
        the tarball it fetches comes from storage.googleapis.com, which has been open the whole
        time — so this admits the entry point to a chain whose payload was already allowed. Not
        new reach; the comment on that entry was updated rather than left contradicting the code.
      - `i.getmoshi.app` — `GET /NZr521Lx` (4), moshi's image/link CDN. The narrow counterpart
        to `api.getmoshi.app` in OPEN_HOSTS: this one serves content *to* the guest, so unlike
        the WebSocket host of item 42 the read-only tier genuinely constrains it.
      - `vitest.dev`, `support.circleci.com` — one GET each, doc pages. Exactly the item-31
        shape: what the agent read while working, not what a tool depends on, and opening them
        is whack-a-mole by nature. Note `support.circleci.com` is a *different host* from
        `circleci.com`, which has its own handler (section 3a) — entries here are exact hosts,
        so this grants nothing on the credentialed one.

49. **Three more api.github.com writes: review replies, comment deletion, branch rename
    (2026-09-03).** The rest of that same sweep. All three were in `votingworks/vxsuite`, i.e.
    already inside WRITE_ORGS — they were denied because no path rule covered the op, which is
    the "a tool is actually broken" class the deny log exists to surface.
    - **`POST /repos/{o}/{r}/pulls/{n}/comments/{id}/replies`** (3 denies, 08-27) →
      `REPLY_WRITE_RE`. Transport parity, not new permission: `addPullRequestReviewThreadReply`
      has been an allowed mutation since item 41, and the comment there *predicted this exact
      endpoint* would eventually be needed ("add a path regex if a client ever needs that
      transport"). It did. The test that pinned it as denied is replaced by the block that
      pins it allowed-and-org-gated.
    - **`DELETE /repos/{o}/{r}/issues/comments/{id}`** (2 denies, 08-31) → `DELETE_COMMENT_RE`,
      plus **`deleteIssueComment`** in `MUTATION_ALLOW`. Both halves, because the log shows the
      client doing what the merge attempt in item 31 did: try REST, 403, fall through to
      GraphQL, 403 again, 26 seconds later. Destructive but at the narrowest grain there is —
      one comment, in a repo whose comments the guest could already rewrite wholesale via the
      long-allowed `updateIssueComment`. Needed no resolver change: the `IssueComment` fragment
      has been in `_RESOLVE_Q` since item 41's audit. `deletePullRequestReviewComment` and
      `deletePullRequestReview` are a different route and stay denied.
    - **`POST /repos/{o}/{r}/branches/{branch}/rename`** (10 denies in 30 seconds, 09-03, a
      batch tidy-up of stale names) → `RENAME_BRANCH_RE`. **The most disruptive rule in the
      file**, and worth saying plainly: unlike a branch DELETE, whose damage is recoverable
      from the reflog and the merged PR, a rename MOVES a ref that open PRs, CI configs and
      other people's checkouts point at. GitHub retargets open PRs and leaves a redirect, so it
      is not destruction — but it is visible to everyone else in the repo, which the other
      writes here mostly are not. Gated identically: WRITE_ORGS only.
    - The branch names arrive percent-encoded (`brian%2Fesm-lib-batch-3`), so the rename rule
      takes `DELETE_REF_RE`'s treatment exactly — `%2F` is the one escape the charset admits,
      and `_ref_is_plain` segment-checks the decode so a `..%2F` tail cannot walk up and
      retarget a repo outside WRITE_ORGS. The new name rides in the JSON body and needs no
      inspection: it can only land inside the repo just authorized.
    - Tests now 536 cases (+53): allow/deny per org and per case-folding, `%2F` and literal
      traversal through both the repo and the ref segment, non-numeric ids, subpaths and
      neighbouring endpoints (`/branches/{b}/protection`, `/issues/{n}`, `/pulls/comments/{id}`)
      pinned denied, wrong methods denied, and the paired `deleteIssueComment` mutation both
      ways. Plus the item-48 hosts: GET/HEAD through, POST denied, no creds injected, and
      exact-host denies (`agentclientprotocol.com` bare).
    - **Deploy: `./apply.sh`** from the flake root, as item 46 records.

50. **Turborepo telemetry: silenced in the guest, still denied at the gate (2026-09-03).**
    `POST telemetry.vercel.com/api/turborepo/v1/events` was **4055 of the 4153** deny records
    in the sweep above once the two known-noise hosts are dropped — 97% of what was left, and
    43% of every deny record in the archive. Three options were on the table and the middle one
    was taken:
    - *Allowlist it* — rejected. It is a POST with a body, so it cannot ride READ_ONLY_HOSTS
      (GET/HEAD only) and would need an OPEN_HOSTS-shaped exception: an unrestricted outbound
      body channel to a third party, which is the exact thing this gate exists to prevent.
    - *Filter it out of the deny-log queries*, the way README already does for datadog and
      mcp-proxy — treats the symptom. The cost of the noise is not that it is ugly, it is that
      it buries the ~2% of denies that mean something is broken; the item-49 findings were
      sitting under 4000 lines of it.
    - **Stop sending it**, which is what was done: `TURBO_TELEMETRY_DISABLED = "1"` in
      `home.sessionVariables` in `hosts/vxdev/home.nix`. The guest's shells both pick up
      hm-session-vars (bash via the `bashrcExtra` line, fish natively), so turbo inherits it
      from any shell that runs a build. The gate is unchanged and still denies the host, so
      this is defence in depth rather than a replacement for the rule — anything that runs
      turbo without the variable still 403s.
    - **This half deploys inside the guest, not from here.** `apply.sh` activates the machine
      it is run on, so the addon change (items 48/49) goes out with `./apply.sh` on `work`,
      while this variable needs `./apply.sh vx@vxdev` run in the VM — the flake is checked out
      there too. Doing only the host half leaves the gate correct and the log still noisy.

51. **CircleCI's presigned-S3 artifact bucket opened read-only (2026-09-10, on request).**
    `circleci-tasks-prod.s3.us-east-1.amazonaws.com` — the four newest denies in the log and the
    only CI host in it, against 196 datadog and 72 turbo-telemetry records that are noise we
    block on purpose (item 50 for the latter). The requests are plain artifact reads:

    ```
    GET /storage/artifacts/81c7f65e-…/ac5b5cf2-…/0/apps/mark-scan/integration-testing/
        test-results/server-output.log?X-Amz-Algorithm=AWS4-HMAC-SHA256&…&X-Amz-Expires=60&…
    GET …/test-results/screenshots-basic-election-flow-chromium/error-context.md?…
    ```

    …i.e. a failed mark-scan integration run's server log and playwright error context, fetched
    twice (the second attempt 40s after the first — the presigned URL had been re-minted, so this
    was someone retrying, not a redirect loop).

    **This is item 43's explicit deferral, now answered.** That item listed this host under
    "deliberately not opened … a separate question from this one", correctly: it arrived in the
    log while a *credentialed write* was being added, and bundling an unrelated read into that
    review would have been the wrong way to decide it. Asked on its own it is a much smaller
    question, and the answer is the one item 30 already gave for the other artifact host.

    **Same shape as `output.circle-artifacts.com` (item 30), and additive to it — not a
    replacement.** CircleCI has two artifact fronts and this is the second; opening the frontend
    in item 30 left the presigned-S3 payloads still 403ing, the same redirect-target gap item 30
    itself was about. The old host is left in place: nothing says it stopped serving anything, and
    removing it on that guess would break artifact reads on any project still using it.

    **What the entry does and does not give.** It is a plain `READ_ONLY_HOSTS` line, so GET/HEAD
    only and **no credential is injected** — neither `GH_PAT` nor `CIRCLE_TOKEN` (asserted by two
    tests). It needs none: the URL carries its own AWS SigV4 signature with a 60-second
    `X-Amz-Expires`, minted by CircleCI for whoever already had API access to ask. The guest
    cannot mint one itself, which is worth stating plainly — this entry is only useful to a guest
    that already got a signed URL through the credentialed `circleci.com` read path.

    **Exact host, as always.** `circleci-tasks-staging.…` and the region-bare
    `circleci-tasks-prod.s3.amazonaws.com` are both pinned as denied by tests; the entry covers
    one bucket in one region, which is all the log shows. Should a second region appear, it will
    appear as a deny and can be added then.

    - Tests now 544 cases (+9 net): the read allowed with its signature intact, HEAD allowed,
      PUT/POST/DELETE denied, the staging and region-bare neighbours denied, and the two
      no-credential assertions. The old `ci/tasks_s3_denied` pin from item 43 is **removed** —
      it asserted exactly the behaviour this item reverses, so leaving it would have failed.
    - Deploy: `./apply.sh` on `work`. Host-side only; nothing changes in the guest.

52. **`app.circleci.com` opened read-only (2026-09-14, on request).** The ask was one URL —
    `https://app.circleci.com/api/v2/insights/github/votingworks/vxsuite/flaky-tests`, the
    flaky-test summary for vxsuite — and the answer is a plain `READ_ONLY_HOSTS` line for the
    host, the same tier the two artifact hosts sit in.

    **This reverses item 43's `ci/app_subdomain` pin, and the reasoning it rested on has not
    changed so much as run out.** That pin said "app. is not listed", and was right for what it
    covered: item 43 was adding a *credentialed write*, and letting the SPA host ride along on
    that handler would have put the rerun POST and the `CIRCLE_TOKEN` behind a second hostname
    nobody had reviewed. That is still true and still enforced — `app.circleci.com` gets the
    read tier, never `_handle_circleci`, so the rerun POST on it is denied and no token is
    injected (three tests pin this). What the pin did *not* decide is whether plain reads
    belong, which is what was asked here, and is a much smaller question.

    **It grants no reach the gate did not already have.** `circleci.com`'s own GET/HEAD are
    already allowed uncredentialed (section 3a), and `app.circleci.com` fronts the same
    `/api/v2/…` surface — the insights endpoints answer on both. So this is not a new capability
    but the same one at the hostname the UI hands you: the alternative was the guest rewriting
    every URL it copies out of a CircleCI page, which is a rule that gets quietly wrong rather
    than enforced.

    **Host-level, not path-level, deliberately.** A gate on `/api/v2/insights/` alone would look
    tighter and buy nothing, because every path it excluded is readable on `circleci.com`
    already; it would only add a second place to edit each time a read moves. The tier's own
    bound is the real one: GET/HEAD only, no credential, writes denied.

    - Public project, so the read answers unauthenticated — same footing as the other CircleCI
      reads. A private project would 404 it, which is a deny by another name.
    - Tests now 552 cases (+8 net): the flaky-tests read and its HEAD allowed, an SPA page read
      allowed, POST/PUT/DELETE denied, `ui.circleci.com` and `x.app.circleci.com` denied (exact
      host, as always), and no headers injected. `ci/app_subdomain` is **replaced** by
      `ci/app_rerun_post`, which pins the part of item 43's intent that still holds: the rerun
      write does not reach this host.
    - Deploy: `./apply.sh` on `work`. Host-side only; nothing changes in the guest.

53. **Turborepo's version-pinned schema hosts opened read-only (2026-09-22, on request).** The
    ask was "`*.turborepo.dev`, unless it's just analytics". The deny log had six records, all
    the same read on three hosts: `GET`/`HEAD /schema.json` on `v2-11-2`, `v2-11-1` and
    `v2-10-5.turborepo.dev` — a `turbo.json` `"$schema"` pinned to a release rather than the
    bare `turborepo.dev/schema.json` item 40 opened. Not analytics: turbo's telemetry goes to
    `telemetry.vercel.com` (item 50), which this does not touch.

    **A pattern, not a wildcard, and not a list.** One host per turbo release means an exact list
    would 403 again on every upgrade, so this adds the file's first host *pattern*:
    `READ_ONLY_HOST_PATTERNS`, full-matched, same GET/HEAD/no-creds policy as `READ_ONLY_HOSTS`.
    Its one entry is `v\d+-\d+-\d+\.turborepo\.dev` — the release shape only. A bare
    `*.turborepo.dev` was not taken: it would also admit any collector or upload host Vercel puts
    under that domain later, and read-only would not stop a GET from carrying data out in its URL.

    - The tier-overlap and POST-exception asserts are over the exact sets and are unchanged; a
      pattern host cannot take a POST exception, which is fine since none is needed.
    - Tests now 560 cases (+7): a versioned GET and HEAD allowed, POST denied, no headers
      injected, and `telemetry.turborepo.dev`, a nested `a.v2-11-2.…` and a
      `v2-11-2.turborepo.dev.evil.com` suffix all denied.
    - Deploy: `./apply.sh` on `work`. Host-side only.

54. **Codex: OpenAI's API hosts tunnelled, its release host read-only (2026-09-22, on
    request).** `home/core/codex.nix` bootstraps Codex into `~/.local/bin` on every machine,
    and on the guest it silently did nothing: `chatgpt.com/codex/install.sh` and
    `releases.openai.com` both 403'd (only the installer's GitHub fallback,
    `api.github.com`, was reachable). Getting the binary on was never the real question,
    though. Codex is useless without its API, so the ask was taken as "full Codex on vx".

    **This is a second api.anthropic.com, knowingly.** Codex's traffic is prompts and code
    going out, so the read-only tier cannot express it. It gets what Claude Code got in
    deviation 4: `--ignore-hosts` in the unit, tunnelled rather than bumped, never seen by the
    addon. The guest's OpenAI login lives in the guest (`~/.codex/auth.json`), same as the
    Anthropic subscription token, and the host never sees it. The cost is the same too: an
    uninspected channel from an assumed-compromised guest to a third party, now to two
    third parties.
    - Tunnelled: `chatgpt.com` (inference for a ChatGPT sign-in, at `/backend-api/codex/…`),
      `auth.openai.com` (login and token refresh; use `codex login --device-auth`, since the
      guest has no browser for the localhost callback), `api.openai.com` (inference for an API
      key). The installer also lives on `chatgpt.com`, so tunnelling that host covers it. A
      path-scoped read-only rule for `/codex/install.sh` would have been dead code.
    - Read-only (`READ_ONLY_HOSTS`): `releases.openai.com`, which serves the channel manifest
      and every asset straight from that host, with no redirect (checked from the host). The
      updater reads it too.
    - **Left filtered:** every other OpenAI name. The `--ignore-hosts` patterns are exact, so
      `ab.chatgpt.com` (telemetry) and bare `openai.com` still hit the addon and 403. Widen
      from the deny log if Codex turns out to need more.
    - Tests +9: the release host's GET allowed, POST denied, no headers injected; the three
      tunnelled hosts denied if one ever reaches the addon; `ab.chatgpt.com` and `openai.com`
      denied.
    - Deploy: `./apply.sh` on `work` (unit and addon), then `./apply.sh` on vx to run the
      bootstrap.

55. **`viteplus.dev` opened read-only (2026-10-07, on request).** The deny log showed exactly
    two hits, seconds apart: `GET /` and `GET /guide/`, both `host not on allowlist`. That is
    the item-31 doc-site shape — the agent reading the manual for `vp`, which the guest
    already runs — and it gets the same answer `vitest.dev` got in item 48: `READ_ONLY_HOSTS`,
    GET/HEAD only, no credentials injected, writes denied.
    - Nothing executable rides on this. `home/vite-plus.nix` pins the `vp` binary from a
      GitHub release (`objects.githubusercontent.com`, long open), and the node and pnpm
      toolchains vp installs come from `nodejs.org` and `registry.npmjs.org`, open since
      item 13 (and `unofficial-builds.nodejs.org`, item 47). The host serves docs, and a
      docs host is all this admits.
    - Exact host, as always: nothing under `*.viteplus.dev` is reachable until it shows up in
      the deny log with a reason.
    - Tests +4: `/` and `/guide/` GET allowed, POST denied, no headers injected.
    - Deploy: `./apply.sh` on `work`, then on `judy` — the policy is one file shared by both
      hosts, and a change is live only where it was switched.

56. **`oxc.rs` opened read-only (2026-10-07, on request).** Asked for directly, not pulled from
    the deny log (the proxy host was not reachable from the editing session, so no hit count
    is recorded here). The host is the docs site for oxc — oxlint, oxfmt, and the parser and
    resolver that vite-plus (item 55) bundles — so it is the item-31 doc-site shape again and
    gets the vitest.dev/viteplus.dev answer: `READ_ONLY_HOSTS`, GET/HEAD only, no credentials
    injected, writes denied.
    - Nothing executable rides on this. The oxc binaries ship as npm packages from
      `registry.npmjs.org` (open since item 13) and ride inside the `vp` binary pinned by
      `home/vite-plus.nix`. The host serves docs, and a docs host is all this admits.
    - Exact host, as always: nothing under `*.oxc.rs` is reachable until it shows up in the
      deny log with a reason.
    - Tests +4: `/` and `/docs/guide/usage/linter.html` GET allowed, POST denied, no headers
      injected.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

57. **VS Code server download opened read-only (2026-10-07, from the deny log).** Remote-SSH
    into the guest 403'd at `update.code.visualstudio.com GET
    /commit:a5b50095…/server-linux-x64/stable` (15:13:00). Checked from the host: that URL is a
    302 to `vscode.download.prss.microsoft.com/dbazure/download/stable/<sha>/
    vscode-server-linux-x64.tar.gz`, and the `cli-alpine-x64/stable` bootstrap the newer
    Remote-SSH flow uses 302s to the same prss host. So this is the item-31 playwright shape —
    a front host that redirects the payload elsewhere — and gets the same answer: both hosts
    in `READ_ONLY_HOSTS`, GET/HEAD only, no credentials injected, writes denied.
    - **This admits an executable**, like `downloads.claude.ai` and `releases.openai.com`
      (item 54): the server tarball is Microsoft-signed over TLS to a Microsoft host, and the
      guest runs it either way — the log shows the server already up and phoning out 24
      seconds after the download was denied, which is Remote-SSH's local-download-and-scp
      fallback. Opening the fetch changes where the bytes come from, not what runs.
    - **Seen in the same burst and deliberately not opened:** `marketplace.visualstudio.com`
      (extension gallery; the `extensionquery` is a POST), `main.vscode-cdn.net`
      (`/extensions/marketplace.json`, `copilotChat.json` recommendation manifests),
      `default.exp-tas.com` (`/vscode/ab`, A/B experiment assignment), and
      `mobile.events.data.microsoft.com` (`/OneCollector/1.0`, telemetry, 20+ POSTs/min).
      None was asked for; the editor connects and works without them. The telemetry one
      stays shut on the standing rule (item 31's `play.googleapis.com` call). If extensions
      on the remote turn out to matter, that is a separate ask with its own POST to weigh.
    - Exact hosts: `*.visualstudio.com` and `*.prss.microsoft.com` stay denied beyond the two
      names listed (the playwright prss host is its own entry, item 31).
    - Tests +11: both hosts' GET allowed, POST denied, no headers injected; the cli-alpine
      path allowed; the four not-opened hosts pinned denied.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

58. **Electron opened read-only: `www.electronjs.org` + `artifacts.electronjs.org` (2026-10-08,
    on request).** Asked for directly, not pulled from the deny log: the docs host first, then
    "whatever is needed to download Electron binaries". Traced from the host:
    - **The binary itself needs nothing new.** `npm install electron` runs `@electron/get`,
      which fetches `electron-v<ver>-<os>-<arch>.zip` and `SHASUMS256.txt` from
      `github.com/electron/electron/releases/download/v<ver>/`, a 302 to
      `release-assets.githubusercontent.com`. Both have been open since item 13 (github.com
      release assets) and the release-assets CDN entry. Tests now pin that chain so it cannot
      regress silently. (`ELECTRON_MIRROR` could point elsewhere; it is unset, so the default
      GitHub path is what the guest uses.)
    - **Native-module rebuilds need one more host.** `@electron/rebuild` / node-gyp fetch the
      Node headers for the Electron ABI from `www.electronjs.org/headers/v<ver>/
      node-v<ver>-headers.tar.gz` (+ `SHASUMS256.txt`), which 302s to
      `artifacts.electronjs.org/headers/dist/v<ver>/…`. That is the item-57 redirect-target
      pair shape, same answer: both in `READ_ONLY_HOSTS`, GET/HEAD only, no credentials
      injected, writes denied. The artifacts host serves C headers tarballs, not executables.
    - **The www host is also the docs site** (`/docs/latest/`), the item-31 doc-site shape,
      oxc.rs (item 56) treatment. It answers 200 directly for docs; only `/headers/` redirects.
    - The bare apex `electronjs.org` 301s to www and is not listed; a guest hitting the apex
      gets denied and should use the www name. Nothing else under `*.electronjs.org` is
      reachable until it shows up in the deny log with a reason.
    - Tests +14: docs GET allowed on www, POST denied, no headers injected, apex pinned denied;
      headers front path and SHASUMS allowed on www; artifacts GET allowed, POST denied, no
      headers injected; the GitHub zip + SHASUMS and the release-assets hop allowed with no
      credentials injected.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

59. **Yarn opened read-only: `registry.yarnpkg.com` (+ audit POSTs) and `repo.yarnpkg.com`
    (2026-10-08, on request).** Asked for as "the yarn registry hosts", not pulled from the deny
    log. Traced from the host and from corepack's `config.json`:
    - **`registry.yarnpkg.com`** is Yarn's mirror of the npm registry. Yarn 1 lockfiles pin every
      `resolved` URL to it, so a `yarn install` in a Yarn 1 project never touches
      `registry.npmjs.org` (open since item 13) and was 403ing wholesale. Berry's
      `npmRegistryServer` defaults to it too, and corepack fetches Yarn 1 itself from
      `/yarn/-/yarn-1.22.22.tgz` there. Same treatment as the npm registry: `READ_ONLY_HOSTS`,
      GET/HEAD, no credentials injected, publish (PUT) and every other write denied.
    - **Audit POSTs, mirrored from the npm entry (item 31):** `READ_ONLY_POST_PATHS` gets
      `/-/npm/v1/security/advisories/bulk` (Berry `yarn npm audit`) and
      `/-/npm/v1/security/audits` (Yarn 1 `yarn audit`, the older full-tree endpoint). Both
      answer 200 to POST from the host. Same honest cost as item 31 — a lockfile-shaped JSON
      body to a fixed path on a known host, not inspected — and the same revocation: delete the
      entry and the host drops back to GET/HEAD-only. If audits are not wanted here, that is
      the line to cut.
    - **`repo.yarnpkg.com`** serves the Berry bundle, `/<ver>/packages/yarnpkg-cli/bin/yarn.js`,
      plus the `/tags` version index. That is what corepack uses for `yarn >= 2.0.0` and what
      `yarn set version` fetches, so a Berry project cannot start without it. **This admits an
      executable** (a JS bundle the guest then runs), like `update.code.visualstudio.com`
      (item 57) — corepack checks it against the `packageManager` hash in the project, and it
      runs as the user either way. The host answers 404 to HEAD and 200/206 to GET; the gate
      allows both methods, the client uses GET.
    - **Not opened:** `yarnpkg.com` (docs; not asked for) and `classic.yarnpkg.com`
      (`/latest.tar.gz` 302s to `github.com/yarnpkg/yarn/releases/download/…`, which is open
      already, so the redirector adds nothing). Both pinned denied.
    - Exact hosts, as always: nothing else under `*.yarnpkg.com` is reachable until it shows up
      in the deny log with a reason.
    - Tests +18: registry GETs (unscoped, scoped, tarball, Yarn 1 tgz) allowed with no headers
      injected; both audit POSTs allowed, other POST/PUT/prefix denied, the Yarn 1 path not
      cross-granted to `registry.npmjs.org`; repo bundle + `/tags` GET allowed, POST denied, no
      headers injected; docs and classic hosts pinned denied.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

60. **ocrs OCR models opened read-only: `ocrs-models.s3-accelerate.amazonaws.com` (2026-10-10,
    on request).** `ocrs-cli` fetches `text-detection.rten` and `text-recognition.rten` from this
    public bucket via its S3 Transfer Acceleration endpoint. Checked from the host: both answer
    200 directly (`server: AmazonS3`, no redirect, ~2.5 MB and ~9.7 MB), and `/` answers 403, so
    the bucket does not list. `READ_ONLY_HOSTS`, GET/HEAD, no credentials injected, writes denied.
    - **Also asked about opening S3 hosts more generally — not done.** Same answer as item 30,
      and it holds even for a GET-only tier: anyone can create a bucket, and a GET to a bucket
      the attacker owns lands the full URL (path + query, i.e. whatever the guest encodes there)
      in that bucket's server access logs / CloudTrail data events. A `*.s3*.amazonaws.com`
      entry would be a general exfil channel that looks like downloads. Vendor read-only hosts
      don't have this problem because the guest can't pick who owns them. So buckets stay one
      exact host at a time, like `vxdesign-staging` (item 30) and `circleci-tasks-prod` (item 51).
    - Exact name only: the same bucket as `ocrs-models.s3.amazonaws.com` (virtual-hosted,
      non-accelerated) and path-style `s3-accelerate.amazonaws.com/ocrs-models/…` are not
      listed; neither is any other accelerate bucket. All pinned denied.
    - Tests +8: both model GET/HEAD allowed, PUT/POST denied, no headers injected; the plain-S3
      name, path-style accelerate, and another accelerate bucket pinned denied.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

61. **`deb.nodesource.com` opened read-only (2026-10-19, on request).** The ask was
    `https://deb.nodesource.com/setup_26.x`, NodeSource's apt-repo bootstrap for Node 26.
    Checked from the host: the script fetches `/gpgkey/nodesource-repo.gpg.key` and writes a
    sources entry for `/node_26.x`, all on the same host, so one exact entry covers the whole
    install. It sits beside `apt.postgresql.org` and `cli.github.com` in `READ_ONLY_HOSTS`:
    GET/HEAD only, no credentials injected, writes denied.
    - **This admits an executable** (the `nodejs` .deb, and the setup script itself if piped to
      a shell). Integrity is apt's gpg signature against the NodeSource key, the same story as
      the other extra apt repos; the script's own bytes are trusted only by TLS to the host.
    - Exact host: `rpm.nodesource.com` and the rest of `*.nodesource.com` stay denied.
    - Tests +6: setup script, gpg key, and repo `InRelease` GET allowed, POST denied, no
      headers injected, `rpm.nodesource.com` pinned denied.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

62. **Comment edits opened on api.github.com (2026-10-20, on request).** The deny log showed six
    `PATCH /repos/votingworks/arlo/pulls/comments/{id}` in three seconds — a client revising its
    own inline review comments. Inside WRITE_ORGS, so the "a tool is actually broken" class.
    - **`PATCH /repos/{o}/{r}/(issues|pulls)/comments/{id}`** → `COMMENT_EDIT_RE`. Both forms in
      one rule: `/issues` is REST parity for the long-allowed `updateIssueComment`, and `/pulls`
      (review comments) is the same body text the guest can already post via `REPLY_WRITE_RE`
      / `addPullRequestReviewThreadReply`. Editing rewrites what it could have written.
    - **`updatePullRequestReviewComment`** in `MUTATION_ALLOW`, with a new
      `PullRequestReviewComment` fragment in `_RESOLVE_Q` (without it the op would be allowlisted
      and then denied as "no resolvable target org", the item-38 trap).
    - PATCH only. Deleting a review comment (REST `DELETE /pulls/comments/{id}` and
      `deletePullRequestReviewComment`) stays denied, as item 49 left it.
    - Tests +20: allow/deny per org and case-folding, `%2f` traversal, non-numeric id, subpaths
      and neighbouring endpoints (`/issues/{n}`, `/pulls/{n}/comments`) pinned denied, other
      methods denied, both GraphQL edit ops, the resolver fragment, and review-comment delete
      still denied.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

63. **`releases.herdr.dev` opened read-only (2026-11-08, on request).** The guest's home config
    now installs herdr-core (`home/core/herdr-core-package.nix`), so that the Herdr desktop app
    on the host can run terminals in the guest over SSH. Its nix fetch 403'd here. herdr-core's
    tarballs and `latest.json` manifests are published only on this host: the GitHub repo has
    tags but no releases, so there's no already-open mirror to point at. `herdr.dev` was opened
    in item 8, but entries are exact hosts.
    - Checked from the host: the tarball and the manifest both answer 200 directly (behind
      Cloudflare), with no redirect, so one entry covers the fetch.
    - **This admits an executable** (the static `herdr-core` binary). Integrity is the hash
      pinned in the nix package. That covers the guest's nix fetch. A `curl | sh` of herdr's
      own installer in the guest would also get through now, trusted only by TLS and the
      manifest's sha256.
    - GET/HEAD only, no credentials injected, writes denied. Exact host: `api.herdr.dev` and the
      rest of `*.herdr.dev` stay denied.
    - Tests now 659 cases (+6): tarball and manifest GET allowed, HEAD allowed, POST denied, no
      headers injected, another subdomain pinned denied.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

64. **`votingworks-apt-snapshots.s3.us-west-2.amazonaws.com` opened read-only (2026-11-09, on
    request).** This is the bucket item 45 set aside as "its own decision". Deny-log evidence:
    `GET /kiosk-browser/kiosk-browser_1.4.0_amd64.deb` at 09:43:56, from kiosk-browser's
    `make all`. Its `script/install-dependencies.sh` runs `curl -f` for a prebuilt .deb of the
    current version and falls back to a source build if that fails, so the deny only cost a
    prebuilt shortcut, never the build.
    - Checked from the host: `kiosk-browser_1.0.0` and `_1.1.0` answer 200 (`server: AmazonS3`,
      no redirect). `_1.4.0` (the current version) and `1.2.0`–`1.3.2` answer 403 because they
      aren't published. The bucket doesn't allow listing, so S3 answers 403 for a missing key.
      **So this entry does not change today's build**. It takes effect once a prebuilt for the
      current version is uploaded.
    - Why one exact bucket is acceptable here despite item 60's no-S3-wildcard rule: the
      VotingWorks org owns this bucket, so a GET can't put a URL in an attacker's access logs.
      **This admits an executable** (.deb packages, which get `dpkg -i`'d). Integrity rests on
      TLS and the bucket's write ACL only: there's no signature or pinned hash.
    - GET/HEAD only, no credentials injected, writes denied. Exact regional virtual-hosted name
      only: the bare `votingworks-apt-snapshots.s3.amazonaws.com`, path-style
      `s3.us-west-2.amazonaws.com/votingworks-apt-snapshots/…` and other buckets in the region
      are all pinned denied.
    - Tests now 667 cases (+8).
    - Deploy: `./apply.sh` on `work`, then on `judy`.

65. **Copilot CLI: a separate host-side token, swapped in for a guest placeholder (2026-11-13,
    on request).** Copilot CLI's `/login` in the guest failed. Deny log:
    `POST github.com/login/device/code` at 10:25:51, "github.com non-read method denied". It
    didn't get any further, but older logs show what would have failed next:
    `api.individual.githubcopilot.com /models` and `api.githubcopilot.com /agents/...` were
    both denied as not on the allowlist. `api.github.com/copilot_internal/{v2/token,user}`
    already worked, with GH_PAT injected.
    - **Not the Codex route (item 54).** Two options were considered:
      - **B:** open the device flow on github.com and tunnel the inference hosts. This puts a
        real `gho_` token in the guest, which could leave over the tunnel and would work from
        anywhere.
      - **A (chosen):** keep the guest credential-free, as with GitHub and CircleCI.
    - **Separate token, not GH_PAT.** GH_PAT on the deployed hosts turned out to be a classic
      `ghp_` token, despite the template saying fine-grained. Copilot refuses
      classic tokens, and a classic token can't get the Copilot Requests permission anyway.
      The new `COPILOT_TOKEN` is fine-grained with a personal owner, public repos read-only,
      no repository permissions, and the "Copilot Requests" account permission only. It can't
      write to GitHub. If it's missing, Copilot requests are denied one by one, like
      `CIRCLE_TOKEN`; the gate still starts.
    - **Placeholder swap, not overwrite.** The guest holds
      `COPILOT_GITHUB_TOKEN=github_pat_vmguard_placeholder_swapped_in_host_side`
      (`hosts/vxdev/fish/20-vmguard.fish`). It has the `github_pat_` shape so the CLI's local format check
      passes. On the Copilot hosts the addon replaces the placeholder wherever it appears in
      `Authorization`, and leaves any other value alone. That keeps a short-lived Copilot
      session token working, if the CLI mints one via `/copilot_internal/v2/token`, which
      itself now gets COPILOT_TOKEN rather than GH_PAT (reads only).
    - **Bumped, not tunnelled**, since the header has to be rewritten. That also adds a log
      line for each request (kind `COPILOT`, so inference POSTs don't bury the real `WRITE`
      audit records), plus one path rule: **no writes under `/agents` on
      `api.githubcopilot.com`**. That's the cloud coding agent's job API, which opens PRs from
      GitHub's side and would get round WRITE_ORGS. Its reads stay open.
    - Request bodies aren't inspected, so this is a third uninspected-content channel to a
      model provider, alongside api.anthropic.com and the OpenAI hosts.
    - **Left denied:** `copilot-telemetry.githubusercontent.com`,
      `copilot-proxy.githubusercontent.com`, `api.business.githubcopilot.com` (the seat is
      personal), and the device-flow POSTs on github.com. Don't `/login` in the guest.
    - **Not verified yet:** whether the CLI starts with the placeholder, and whether it calls
      paths not mapped here. Watch the deny log on the first run. If the placeholder doesn't
      work, the fallback is B.
    - Tests now 694 cases (+27): inference reads and POSTs allowed on both hosts; `/agents`
      POST/PUT/DELETE denied, and `/agentsx` not caught by the rule; placeholder swapped under
      both `Bearer` and `token`; a session token left alone; no header added when there's
      none; GH_PAT never used; denied when the token is unset; `/copilot_internal` gets the
      Copilot token for reads only, while other api.github.com paths keep GH_PAT; telemetry,
      proxy, business and device-login all denied.
    - Deploy: add `COPILOT_TOKEN` to `/etc/vmguard/secrets.env` on each host, then
      `./apply.sh` on `work` and `judy` (addon), then `./apply.sh` on vx (the placeholder),
      then open a new shell there.
66. **`doc.rust-lang.org`, `plugins.dprint.dev`, `www.githubstatus.com` opened read-only
    (2026-11-16, on request).** The user asked for the Rust docs and a sweep of the deny log
    for other candidates. I swept 11-03 through 11-16, and the user picked these two from it.
    - `doc.rust-lang.org`: one GET of `/stable/cargo/reference/resolver.html` (11-16 09:14). It's
      in the item 31 doc-site tier. The user asked for "docs.rust-lang.org", but that host only
      301s to `doc.rust-lang.org` and nothing requested it, so it stays denied (pinned).
    - `plugins.dprint.dev`: 75 denied GETs on 11-15, dprint retrying its `json`, `markdown`,
      `toml`, `typescript` and `g-plane/pretty_yaml` .wasm plugins and `exec-0.5.1.json`, so
      formatting was broken. Checked from the host: the .wasm files answer 200 directly, and
      the exec manifest 302s to `/dprint/dprint-plugin-exec/0.5.1/asset/plugin.json` on the
      same host. That manifest names GitHub release zips plus a sha256 each, and the github
      release hosts were already open, so one entry covers it.
      **This admits executable code.** The wasm plugins run sandboxed inside dprint. The exec
      plugin is a native binary whose checksum comes from this same host, so integrity is TLS
      unless the repo's dprint config pins `@<checksum>` itself.
    - `www.githubstatus.com`: three GETs of `/api/v2/status.json` and `summary.json` (11-05),
      an agent checking for an outage. This is weak evidence, but it's harmless.
    - GET/HEAD only, no credentials injected, writes denied, exact hosts (`api.dprint.dev` pinned
      denied).
    - **Swept and left shut:** datadog intake (8.5k POSTs) and `mcp-proxy.anthropic.com` plus
      ~20 claude.ai MCP connector hosts (`mcp.slack.com`, `mcp.notion.com`, `*mcp.googleapis.com`,
      …, ~58 POSTs each). These are exfil surfaces and stay blocked, as decided in item 8. The VS Code gallery/marketplace,
      `exp-tas` and telemetry hosts stay shut per item 57. Copilot telemetry/proxy hosts are item 65's call; `gh.io/copilot-install`
      wasn't asked for. `169.254.169.254` and `metadata.google.internal` are cloud metadata
      probes. `tarballs.nixos.org` was a one-off nix fallback HEAD during the herdr fetch that
      item 63 fixed. `releases.herdr.dev` and the apt-snapshots bucket denies predate items 63/64.
    - Tests now 708 cases (+15).
    - Deploy: `./apply.sh` on `work`, then on `judy`.

67. **PR file "Viewed" toggle: `markFileAsViewed` / `unmarkFileAsViewed`, plus a scanner fix for
    directives (2026-12-01, on request).** T3 couldn't toggle "Viewed" on PR files. The deny log
    had `op not in allowlist` with `ops=include,markFileAsViewed,skip,unmarkFileAsViewed` (10:22).
    That was two bugs:
    - **The scanner read directive names as fields.** T3's `SetFileViewed` sends both ops in one
      document, `markFileAsViewed(...)@include(if:$viewed)` beside
      `unmarkFileAsViewed(...)@skip(if:$viewed)`. `_scan_mutation_fields` stepped over the `@`
      and took `include`/`skip` as top-level fields. It now consumes `@name` (a bare `@` fails
      closed). That loses no gate: a directive only gates a field that is still listed and still
      checked, and a test pins that `@skip` can't cover a `deleteRepository` beside an allowed op.
    - **The ops weren't allowed.** Both are now in `MUTATION_ALLOW`. This is reviewer-private
      state on one PR, with no content beyond a path and a flag. The target is `pullRequestId`
      (a top-level variable in T3's document), and the existing PullRequest fragment in
      `_RESOLVE_Q` resolves it, so the WRITE_ORGS gate applies unchanged.
    - Tests +7.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

68. **PR creation over REST: `POST /repos/{o}/{r}/pulls` (2026-12-01, on request).** T3's built-in
    "create PR" failed with `Source control provider github failed in createChangeRequest: GitHub
    returned HTTP 403.` The deny log had `POST /repos/votingworks/vxsuite/pulls` →
    `api.github.com write/mutation denied` (10:58:01). T3 opens PRs over REST, not GraphQL.
    - **`PR_CREATE_RE`**, POST only, anchored at `/pulls`. Transport parity for
      `createPullRequest`, which has been in `MUTATION_ALLOW` since item 14, like `PR_UPDATE_RE`
      (29) and `MERGE_PR_RE` (31). The PR lands in the repo in the path, which is what's checked
      against WRITE_ORGS. A fork `head` in the body only picks the commits proposed.
    - `stack/not_a_stack_path` used `POST /pulls` as its "still denied" example. It now uses
      `POST /issues`, which stays denied.
    - Tests +15: allow per org and case-folding, query string, forbidden org, `%2f` and plain
      traversal, subpaths (`/pulls/{n}/reviews`, `/comments`), trailing slash, `/pullsx`, other
      methods, and neighbouring collections (`/issues`, `/forks`) pinned denied.
    - Deploy: `./apply.sh` on `work`, then on `judy`.

69. **Antigravity back, on Codex's terms (2026-12-08, on request).** T3 Code's Antigravity
    provider runs Google's `agy` CLI, which `home/core/antigravity.nix` now bootstraps on every
    machine. The deny log showed the guest's bootstrap failing at its first step,
    `GET /manifests/linux_amd64.json` on the updater host. Items 32–34 opened Antigravity
    before, with the model backend in `OPEN_HOSTS`. This time it follows item 54 instead:
    an agent's model traffic is prompts going out, so it is tunnelled, not bumped.
    - Tunnelled (`--ignore-hosts` in the unit): `cloudcode-pa.googleapis.com` and
      `daily-cloudcode-pa.googleapis.com` (the model backend), and `oauth2.googleapis.com`
      (the code exchange and token refresh), so the guest's Google refresh token is never
      visible to the host. Sign in with T3's remote sign-in (paste the code from Google's
      completion page), since the guest has no browser.
    - Read-only: the `…run.app` updater (the manifest that the bootstrap and `agy update`
      read) and `www.googleapis.com` (`GET /oauth2/v2/userinfo`; multi-tenant, item 33's
      caveat still applies). The tarball host, `storage.googleapis.com`, never closed.
    - **Not reopened:** `antigravity.google` (the bootstrap does not use its `install.sh`),
      `antigravity-unleash.goog` (the 1.5.26 binary no longer references it),
      `lh3.googleusercontent.com` (avatar), and `play.googleapis.com` (telemetry, items
      32–34). `generativelanguage.googleapis.com` is only for API-key sign-in; widen from the
      deny log if a Google-account session turns out to need anything else.
    - Tests +13 (`ag/*`): the manifest, tarball and userinfo GETs allowed; POSTs on them denied;
      no headers injected; the three tunnelled hosts denied if one ever reaches the addon;
      telemetry, the API-key host and a neighbouring `run.app` name denied. `cc/cloudcode_gone`
      and `cc/oauth_gone` dropped, since `ag/*_bumped` assert the same thing.
    - Deploy: `./apply.sh` on `work` (and `judy`), then `./apply.sh` on vx to run the bootstrap.
    - **Same day: the bootstrap was dropped** in favour of T3 Code installing and updating its
      own managed `agy` runtime. That installer reads the same manifest host and downloads from
      the same bucket, so the rules above are unchanged.
70. **GitHub issue/PR attachments (2026-12-11, on request).** T3 couldn't fetch images or
    videos attached to issues. `github.com/user-attachments/assets/<uuid>` passed and 302'd to a
    presigned URL on `github-production-user-asset-6210df.s3.amazonaws.com`, which the deny log
    showed as `host not on allowlist`. Rendered markdown links the JWT-signed
    `private-user-images.githubusercontent.com` form instead, which was also closed. Both are
    now read-only: GitHub-owned, GET/HEAD only, no credential injected (each URL carries its
    own short-lived signature). Only that one bucket is open, not other `github-production-*`
    buckets. Tests +7 (`ro/user_asset_*`, `ro/private_user_images*`).
71. **`main` of the nixos repo and its own flake inputs is off limits (2026-12-11, on request).**
    The guest could push `eventualbuddha/nixos` `main`, which the hosts build as root: a
    compromised guest could rewrite this file or a host config and wait for the next deploy.
    `PROTECTED_REPOS` (nixos, proj, virsh-usb) keeps every other write in those repos but denies
    moving `main` by any route the policy otherwise allows: a git push naming `refs/heads/main`
    (the receive-pack command list is parsed; push certificates or anything unparseable fail
    closed), REST PR merge, REST delete or rename of `main`, and the GraphQL merge and
    auto-merge ops. The GraphQL check looks up the target repo only when an owner of a
    protected repo is involved, and a failed lookup denies. `main` now moves only by
    `nixos-approve` on a host, and `nixos-deploy` refuses a tip without a YubiKey signature
    (modules/nixos-deploy.nix). Tests +27 (`prot/*`).

72. **moshi removed (2026-12-11, on request).** T3 Code replaced it. `getmoshi.app`,
    `cdn.getmoshi.app` and `i.getmoshi.app` left `READ_ONLY_HOSTS` and `api.getmoshi.app` left
    `OPEN_HOSTS`, which is now empty; that last one closes the only inbound control channel and
    the only unfiltered WebSocket in the policy (item 42). The `open/*` tests use a stand-in host;
    `mo/*` now asserts all four hosts deny.

73. **A second, narrower instance for the vxbuild guest (2026-12-11, on request).** vxbuild
    (vxsuite-build-system: Ansible, Packer/Docker, agents) had been on libvirt's NAT network with
    no gate at all. It now sits on its own isolated network `vxbuild` (bridge `virbr-build`,
    `192.168.125.0/24`, guest at `.10`) behind `vmguard-vxbuild` (modules/vmguard-vxbuild.nix),
    which runs this addon with `VMGUARD_PROFILE=vxbuild`: only the three GitHub handlers,
    `WRITE_ORGS = {"votingworks"}`, no POST exceptions, no open hosts, and its own read-only list
    `VXBUILD_READ_ONLY_HOSTS`. That list starts empty: with `VMGUARD_OBSERVE=1` any other GET/HEAD
    passes and is logged as `OBSERVE`, so one full build shows what belongs in it; then `observe`
    goes false in the module. Model backends are tunnelled as for vxsuite. Own MITM CA in
    `/var/lib/vmguard-vxbuild`, same `secrets.env`. Tests: `tests/test_vxbuild.py`.

74. **vxbuild's lists, from one observed build (2026-12-11).** A v4.1.1 trusted build run on
    vxbuild from the ISO download through the online phase (the offline phase has no network),
    with an `egress-observe` inventory so no existing VM was touched. The nested VMs it builds
    get their own listener (`VMGUARD_INNER_PORT`, 8081): HTTPS tunnelled, never bumped, so the
    images carry no MITM CA, and gated by host only (`VXBUILD_INNER_HOSTS`). They needed proxy
    settings in `/etc/environment` plus a sudoers `env_keep`, and Electron's downloader also
    `ELECTRON_GET_USE_PROXY=1` and `GLOBAL_AGENT_HTTPS_PROXY`. vxbuild itself
    (`VXBUILD_READ_ONLY_HOSTS`) needed Debian (ISO, with a pattern for cdimage's
    `*.ftp.acc.umu.se` redirect targets, and apt), the Claude Code and Codex installers, two
    GitHub content hosts and Nix. Six CONNECTs from the nested VMs to the proxy's own address
    were left out; the build passed regardless. Observe mode is now off.

75. **`xlibre-deb.github.io` and `www.openssl.org` for the nested build VMs (2026-12-15, on
    request).** vxsuite-build-system's trusted-build playbooks fetch the XLibre apt key and repo
    (`xlibre_packages.yaml`) and the FIPS OpenSSL source tarball (`openssl_fips.yaml`), so both
    join `VXBUILD_INNER_HOSTS`. Like the rest of that list they are gated by host only (HTTPS is
    tunnelled, so the method can't be checked); vxbuild itself still can't reach them. vxdev's
    proxy still denies both: trusted builds belong on vxbuild.

76. **Toolchain and package hosts for vxbuild itself (2026-12-15, on request).** Item 74's
    observed build fetched packages only from inside the nested VMs (port 8081), so
    `VXBUILD_READ_ONLY_HOSTS` held just what vxbuild needed to set itself up; work run on vxbuild
    directly (npm, pip, rustup, cargo, apt against `http.us.debian.org`, the XLibre and OpenSSL
    fetches) was denied on port 8080. Added for GET/HEAD: `http.us.debian.org`,
    `xlibre-deb.github.io`, `www.openssl.org`, `www.freedesktop.org`, `nodejs.org`,
    `registry.npmjs.org`, `objects.githubusercontent.com`, `static.rust-lang.org`, `sh.rustup.rs`,
    `www.rust-lang.org`, `index.crates.io`, `static.crates.io`, `crates.io`, `pypi.org`,
    `files.pythonhosted.org`. These are MITM'd like the rest of the outer tier, so a client must
    trust vxbuild's proxy CA.
    Then, from the same log: `registry.yarnpkg.com`, `get.pnpm.io`, `index.rubygems.org`,
    `snapshot.debian.org`, the apt-snapshots S3 bucket, the three Playwright hosts,
    `storage.googleapis.com` (Chrome for Testing, denied in real use) and `dl.google.com`.
    `storage.googleapis.com` serves any public GCS bucket; it is read-only but broad.

77. **The Host header must name the real destination (2026-12-15).** Every rule keyed on
    `pretty_host`, which mitmproxy takes from the Host header, but it connects to `request.host`:
    the CONNECT target, or the host in an absolute-form URL. A guest could CONNECT to any host and
    send `Host: api.github.com`, and the addon would inject `GH_PAT` and forward it there, logged
    as an ordinary `APIREAD`. Reproduced against mitmdump 12.3.1 with a local sink, through a
    CONNECT tunnel and with plain absolute-form HTTP; the same trick passed any allowlist tier
    (read-only, open) to an unlisted host. `request()` now denies any request whose Host header
    differs from `request.host`, before any rule runs. The deny log records the real destination.
    Past logs can't show whether this was ever used, since they record only the Host header.
78. **Copilot Business host (2026-12-16).** Since 2026-12-10 08:42 `/copilot_internal/user` has
    sent the CLI to `api.business.githubcopilot.com`, presumably because the account now has an
    org (Business) seat, so every Copilot call was denied ("Failed to load models: 403"). That host
    joins `COPILOT_HOSTS` with the same token swap. The `/agents` write deny now applies to all
    three Copilot hosts, not just `api.githubcopilot.com`. `exp.*` and `telemetry.*` stay denied.
    Prompts now go through the org's Copilot account and policies.

79. **vxbuild: no decryption, no credential, no writes (2026-12-15, on request).** The balance
    chosen: builds and validation run on vxbuild, and everything that writes to GitHub happens
    on vxdev. So the `vxbuild` profile has no GitHub handlers, no `GH_PAT` (the unit no longer
    reads `secrets.env`) and `WRITE_ORGS` is empty. `tls_clienthello` ignores every vxbuild
    connection, so nothing is bumped and the guest needs no MITM CA. `http_connect` now gates the
    main listener too: the CONNECT target must be in `VXBUILD_OUTER_HOSTS` (renamed from
    `VXBUILD_READ_ONLY_HOSTS`, plus `github.com`, `codeload.github.com`, `api.github.com` and the
    model backends that `--ignore-hosts` used to tunnel), logged as `TUNNEL`. Plain HTTP still
    goes through `request()`, GET/HEAD only.
    - **Cost:** the proxy sees only host names on vxbuild, so a compromised vxbuild can upload
      to any listed host (e.g. any GCS bucket via `storage.googleapis.com`, or `github.com`
      with a token it got elsewhere), unlogged beyond the CONNECT.
    - **vxbuild has no exfiltration channel into vxdev's data:** nothing connects the guests.
      Work's `vx-bundle` (`home/vx-bundle.nix`) opens both ssh sessions and pipes a git bundle
      one way, vxbuild -> vxdev, into `refs/remotes/vxbuild/*`. A vxdev -> vxbuild path (even
      fetch-only ssh: the client's want/have lines are arbitrary bytes) would let vxdev's
      private-repo reads leave through vxbuild's unlogged tunnels, so there isn't one.
    - **GitHub reads on vxbuild** (`gh`, T3 Code's PR views) use a fine-grained token that can
      only read public repos, held in the guest. It adds nothing the tunnels don't already allow.
80. **An error in the filter denies (2026-12-16).** Tested against mitmdump 12.3.1: a script that
    fails at import stops mitmdump at startup ("Error logged during startup, exiting..."), which
    is safe, but an exception inside a hook is logged as "Addon error" and the flow is forwarded
    as if allowed. So any bug a guest could trigger partway through a rule, possibly after
    `GH_PAT` was added, let that request out. `request` and `http_connect` are now wrapped by
    `_fail_closed`, which answers 403 "filter error", logs the traceback, and writes a `DENY`
    record with the exception type. A failing log write is caught the same way, so an unwritable
    `requests.log` now denies everything rather than passing it unaudited.
81. **vxsuite build hosts on vxbuild (2026-12-16, on request).** `VXBUILD_VXSUITE_HOSTS`, joined
    into both `VXBUILD_OUTER_HOSTS` and `VXBUILD_INNER_HOSTS`: `cloud.debian.org` (the Debian
    cloud base image), `update.code.visualstudio.com` and `vscode.download.prss.microsoft.com`
    (VS Code), `pkgs.tailscale.com` (Tailscale), and `www.postgresql.org` (signing key),
    `apt.postgresql.org`, `apt-archive.postgresql.org` (PostgreSQL 16). Host-gated tunnels like
    the rest of both lists; vxdev's profile is unchanged.

## Running it: `Justfile` (RETIRED)

> **THE JUSTFILE IS GONE, DELETED IN THE NIXOS PORT (2026-08-28).** This section, and the two
> after it, describe the **Fedora** install this machine replaced -- a venv in `/opt`, a unit in
> `/etc/systemd/system`, and `just` driving both. They are kept as the record of how things got
> here, not as instructions. Nothing below is runnable on this box.
>
> **Where it all went:** the day-to-day commands are in `README.md` under "VMGuard" -- deploying
> a policy change, the deny/write log queries, credential rotation, forcing a log rotation. The
> one recipe with real logic, `gql-denies`, became `gql-denies.py` next to the addon.
>
> The short version, if you only read one line: **to apply an addon change, run `./apply.sh`
> from the flake root.** `vmguard.nix` stages `egress_filter.py` into the store and the unit's
> `ExecStart` names that store path, so an edit changes the path, changes the unit, and systemd
> restarts the service. There is no copy step.
>
> Why the Justfile could not simply be kept: `just` is not installed here and neither is
> `python3`; every path it referenced is gone (`artifacts/`, `install-host.sh`, `guest-setup.sh`,
> `mitmproxy-conf/`, `scripts/`, `/opt/vmguard`); and `deploy` would have overwritten
> `/etc/systemd/system/vmguard-github.service`, which NixOS now owns as a **symlink into the
> store**. That last one is the dangerous one -- it would have worked, looked fine, and then been
> silently reverted by the next switch. Exactly the unit-drift failure of item 11, one layer up.
>
> The one-time setup recipes are all either done or now declarative: `net-up` (libvirt, done),
> `install` (the whole unit is `vmguard.nix`), `firewall-open` (firewalld is gone; the port is
> `networking.firewall.interfaces."virbr-guard"`), `logrotate-install` (`services.logrotate` in
> the same file), `guest-setup` / `move-nic` (done once, and the guest half lives in the VM's
> disk image, not here), `backout` (would restore a Fedora system that no longer exists).
>
> **Still manual, still outside the store, and untouched by any switch:**
> `/etc/vmguard/secrets.env` and `/var/lib/vmguard/mitmproxy-conf/` -- see the header of
> `vmguard.nix` for why the CA in particular must be preserved rather than regenerated.

A `Justfile` wraps the install/setup/ops commands (run `just` from this dir to list them;
needs `just`, already at `~/.cargo/bin/just`). Setup order: `preflight` → `net-up` →
fill `secrets.env` → `install` (sudo) → `firewall-open` (sudo) → `guest-setup` → `move-nic`.
Day-to-day: `just deploy` (tests, then copies the addon **and the systemd unit** to /opt +
/etc, daemon-reloads and restarts), `just secrets` (pushes `secrets.env` to /etc and restarts —
`deploy` does *not* sync credentials, see item 43), `just denies`, `just gql-denies`,
`just writes`, `just creds`, `just log`, `just status`, `just backout`. Recipes that need
root call `sudo` (interactive prompt); guest recipes go over `ssh vx`. Addon regression
tests live in `tests/test_filter.py` (`just test`, offline — stubs mitmproxy, mocks the org
resolver); creds helper in `scripts/check-creds.py`.

## What has been DONE (safe / reversible, no root needed)

- Created this staging area + captured initial state (`initial-state/`).
- Built `venv/` and installed **mitmproxy 12.2.3** (Python 3.14.3). Note: builds & runs
  fine on Python 3.14 — no wheel issues.
- Wrote & **live-tested** `github_filter.py` under mitmproxy 12 (see `artifacts/`):
  - deny: example.com → 403 "host not on allowlist"; github non-git path → 403;
    write to non-allowed org (torvalds) → 403 "…not in allowed orgs". JSON deny-log written.
  - allow: read advert to any repo is **not** denied (passed upstream).
  - **`--ignore-hosts` tunnelling verified**: a tunnelled host presents its REAL server
    cert (no MITM bump) and bypasses the addon, while non-tunnelled hosts are still
    bumped + 403'd. This is the mechanism the guest uses to reach api.anthropic.com.
- Generated the MITM **CA** → `mitmproxy-conf/mitmproxy-ca-cert.pem` (this is the file the
  guest must trust).
- **Defined + started + autostarted the isolated `vmguard` network** (192.168.124.1/24, no
  `<forward>` ⇒ fail-closed). Verified `virbr-guard` has `192.168.124.1/24`. `default` and
  `vxsuite` are still exactly as they were — nothing is routed through vmguard until a VM
  attaches to it.

## What is NOT yet done — needs YOU (blocked on secrets / root / disruption / guest)

1. **GitHub PAT (required, host-side).** I won't invent it. Fill
   `artifacts/secrets.env.template` → save as `secrets.env` here. Scope it tightly (read
   reach = what the VM can clone; write reach = VotingWorks / eventualbuddha repos you push
   to). One of the two host secrets — the other is the optional `CIRCLE_TOKEN` (item 43),
   which must be a *personal* CircleCI token because v2 rejects project-scoped ones.
2. **Subscription token (required, guest-side — design B).** On a machine with a browser
   (your laptop/host, NOT the isolated guest) run `claude setup-token` (needs Pro/Max) to
   mint a 1-year `CLAUDE_CODE_OAUTH_TOKEN`. It gets placed in the guest by `guest-setup.sh`.
3. **Privileged host install (needs sudo — sudo requires a password here, so I can't run it).**
   Review then run:  `! sudo bash ~/Desktop/vmguard-staging/install-host.sh`
   Creates the `vmguard` user, `/opt/vmguard` (fresh venv + addon), `/var/lib/vmguard`
   (pinned CA), `/etc/vmguard/secrets.env`, and the single `vmguard-github` service.
4. **Move the VM onto the isolated net (DISRUPTIVE — cuts vxsuite's internet, cold-reboots it).**
   Only after step 3 is up.  `bash ~/Desktop/vmguard-staging/move-vm-nic.sh`
5. **Guest side (needs access to the guest; has passwordless sudo).** Copy
   `mitmproxy-conf/mitmproxy-ca-cert.pem` in out-of-band, then run `guest-setup.sh` (trusts
   CA, sets HTTPS_PROXY, installs the subscription token). Also `/login` or rely on the token.
6. **Verify:** clone works; push to non-allowed org → 403; `curl https://example.com` fails;
   `claude -p 'hi'` works via subscription. Watch `/var/lib/vmguard/requests.log` and widen
   `--ignore-hosts` if Claude Code turns out to need hosts beyond api.anthropic.com.

## Files in this staging area

- `artifacts/vmguard.xml` — isolated network (already applied).
- `artifacts/egress_filter.py` — the one addon: the whole egress policy (GitHub gates + PAT
  inject, the CircleCI rerun gate + token inject, third-party read-only hosts, deny-all
  fallback). Was `github_filter.py` until item 27.
- `artifacts/vmguard-github.service` — the one systemd unit (regular proxy on 192.168.124.1:8080,
  with `--ignore-hosts` tunnelling api.anthropic.com).
- `artifacts/secrets.env.template` — fill in GH_PAT (and optionally CIRCLE_TOKEN) → `secrets.env`.
- `mitmproxy-conf/` — generated CA (guest trusts `mitmproxy-ca-cert.pem`).
- `install-host.sh` (sudo), `move-vm-nic.sh` (virsh, disruptive), `guest-setup.sh` (in guest).
- `backout.sh` — undo everything, restore initial state.
- `venv/` — local shakeout venv (the installer builds a fresh one in /opt; this one stays here).

## Back-out summary

`bash ~/Desktop/vmguard-staging/backout.sh` (sudo parts prompt) reverses, in order:
services → VM NIC back to `default` → remove `vmguard` net → remove host files/user →
prints guest cleanup commands. The only change made so far that it touches is the `vmguard`
network (steps 1/2/4 are no-ops until you run the installer/cutover). To undo *only* the
network right now:  `virsh net-destroy vmguard && virsh net-undefine vmguard`.
