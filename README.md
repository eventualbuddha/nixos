# nixos

Personal NixOS flake. The desktop is [niri](https://github.com/niri-wm/niri)
(scrollable-tiling Wayland compositor) + [ghostty](https://ghostty.org/) +
[noctalia](https://github.com/noctalia-dev/noctalia) (shell/bar/launcher). GNOME
and GDM are also installed, and GDM lists both sessions at login.

Loosely inspired by [ctknightdev/nixos](https://github.com/ctknightdev/nixos),
rebuilt from scratch for this hardware/setup rather than adapted from it.

## Layout

```
flake.nix
hosts/
  common.nix              # shared system config across every machine
  <hostname>/             # host-specific: hostname, hardware quirks, overrides
modules/                  # opt-in system modules, imported by the hosts that want them
  vmguard.nix             # the vxdev VM's egress proxy (work)
home/                     # home-manager for "brian"
  core/                   # portable: shell, editor, git, CLI tooling
  desktop/                # niri, noctalia, ghostty, GUI apps, theming
  toolchains.nix          # ambient language toolchains (judy + work only)
```

`home/core` is the half that has no NixOS modules behind it, which is what lets
the standalone `vx@vxdev` config import it on Debian. `home/desktop` assumes
NixOS and a graphical session.

Adding a new machine: run `nixos-generate-config`, drop the two files under
`hosts/<name>/`, add `<name> = mkHost "<name>";` in `flake.nix`. Everything in
`hosts/common.nix` and `home/` applies automatically.

## Applying changes

Changes reach a NixOS desktop host (judy, work) in two steps, both on a host:

```
nixos-approve [<branch>]   # review, then a signed merge into main (YubiKey touch)
nixos-deploy               # sudo; verify main, then nixos-rebuild switch
```

Agents commit on branches, unsigned, and never push `main`; the vxdev VM
cannot (vmguard, NOTES 71). `nixos-approve` shows what the branch adds, makes a
merge commit signed with the host's `sk-` key, and pushes it. `nixos-deploy`
runs as root from the installed system: it fetches `main` into
`/var/lib/nixos-deploy/repo.git`, refuses unless the tip is signed by a key in
the `sk-` subset of `home/core/signing-keys.nix` and descends from the last
deployed commit, and then builds exactly that commit. `nixos-deploy build|test|boot`
work too. `./apply.sh` runs `nixos-deploy`. `nixos-deploy switch --yes` needs
no password; everything else does. Outside a checkout, `nixos-approve
origin/<branch>` works from a cached clone.

From a phone: https://work.tail42107.ts.net:8443/ (tailnet only) lists branches
ahead of `main` with their diffs, and approving one signs the merge with a
passkey (Face ID via 1Password) as a `webauthn-sk-ecdsa` SSH signature. The page
runs as the `nixos-approve` system user; a `brian` user unit pushes what it
signed. A passkey is trusted only once the key `/register` prints is in
`home/core/signing-keys.nix` on `main`. `/register` exists only while
`services.nixos-approve-web.registration` is set, and never replaces a record.

Enrolling a host (once): deploy the first commit that has the module with
`./apply.sh --unverified`, check that commit by hand, then
`sudo nixos-deploy --trust <commit>`.

`./apply.sh --unverified [host]` still builds the local checkout, uncommitted
edits included, for testing a change before approving it.

## Recovery

1. **A broken graphical session**: log out and pick "GNOME" from the session
   dropdown at the GDM login screen. Both sessions are always built, so this
   needs no rebuild.
2. **GDM itself won't come up**: reboot and pick an earlier generation from the
   systemd-boot menu. `work` caps that menu at 10 entries
   (`boot.loader.systemd-boot.configurationLimit`); older generations stay in
   the store either way and are reachable with
   `sudo nixos-rebuild switch --rollback`.

## YubiKey (sudo / polkit)

Run `./enroll-yubikey.sh` once per machine, after the first switch. `pam_u2f`
is configured with `control = "sufficient"`, so your password always still
works even without the key.

Per machine, not once ever: the script enrolls against `pam://$HOSTNAME`,
which is what `pam_u2f` looks up when `security.pam.u2f.settings.origin` is
unset. A credential enrolled under another host's origin is simply never
matched, and because the control is `sufficient` that failure is silent -- it
falls back to the password prompt, which looks exactly like the enrollment not
having taken.

## Git commit signing

Commits are signed with a YubiKey-backed SSH key, per machine. The key is
non-resident, so `~/.ssh/id_ed25519_sign_sk` is the **only** copy -- it cannot
be re-downloaded from the token (`ssh-keygen -K` needs a FIDO PIN, and this
setup is touch-only by design). Back that file up.

Setting up a new machine:

```
ssh-keygen -t ed25519-sk -f ~/.ssh/id_ed25519_sign_sk -C "<email> (git signing, <host>)"
```

Then add the `.pub` line to the `keys` set in `home/core/signing-keys.nix` and re-apply, and
register it at https://github.com/settings/keys as a **Signing Key** (not an
Authentication Key -- GitHub treats those as distinct roles). Every machine
trusts every key in that list, which is what lets `git log --show-signature`
verify commits made on the other machine.

## Setting up a new guest

Guests are Debian 12 with a `vx` user that has passwordless sudo. `P` below is
the guest's proxy (`http://192.168.124.1:8080` for vxdev,
`http://192.168.125.1:8080` for vxbuild) and the CA is that instance's
`mitmproxy-ca-cert.pem` from `/var/lib/vmguard*` on work, copied in out of band
(never through the proxy). For vxdev, `~/vx/guest-setup.sh` on work does steps 1-3.

1. **CA (vxdev only; vxbuild's proxy never decrypts):** into
   `/usr/local/share/ca-certificates/<name>.crt`, then `update-ca-certificates`.
2. **Proxy for everything:** `/etc/profile.d/vmguard.sh` exporting `http(s)_proxy`,
   `HTTP(S)_PROXY`, `no_proxy`/`NO_PROXY` and `GIT_TERMINAL_PROMPT=0`; the same
   proxy variables plus `PIP_CERT` and `REQUESTS_CA_BUNDLE`
   (`/etc/ssl/certs/ca-certificates.crt`) in `/etc/environment`, since services and
   non-login shells skip profile.d; and `Defaults env_keep += "<those names>"` in
   `/etc/sudoers.d/50-vmguard-env`, because sudo strips them otherwise.
3. **apt:** `Acquire::http::Proxy` and `Acquire::https::Proxy` set to `P` in
   `/etc/apt/apt.conf.d/00-vmguard-proxy`.
4. **Nix:** `curl -fsSL https://nixos.org/nix/install | sh -s -- --daemon --no-channel-add`
   (needs `xz-utils`). Then a drop-in at
   `/etc/systemd/system/nix-daemon.service.d/override.conf` setting the proxy
   variables and `NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`: the daemon
   does all substituter traffic and inherits nothing from the shell. Add
   `trusted-users = root vx` to `/etc/nix/nix.conf` so `vm-deploy` can copy paths
   in, and restart `nix-daemon`.
5. **TPM signing key** (if the guest has a vTPM): `vx` in the `tss` group and
   `KERNEL=="tpmrm[0-9]*", GROUP="tss", MODE="0660"` in
   `/etc/udev/rules.d/60-tpmrm.rules`; then `ssh-tpm-keygen` and add the public
   key to `home/core/signing-keys.nix`.
6. **On work:** a `Host` entry in `hosts/work/configuration.nix`, a
   `homeConfigurations."vx@<guest>"` in `flake.nix` and a case in `vm-deploy`
   (`modules/nixos-deploy.nix`); get that onto main and run `vm-deploy <guest>`.
   The first activation renames the stock `/etc/skel` dotfiles to `*.pre-hm`.
7. **By hand:** `claude /login`, and clone vxsuite into `~/code/vxsuite`.

Nested VMs built with vxsuite-build-system's online phase also need the proxy in
their preseed and `/etc/environment`, plus `ELECTRON_GET_USE_PROXY=1` and
`GLOBAL_AGENT_HTTP(S)_PROXY`, which Electron's downloader reads instead
(vxbuild's `~/code/vxsuite-build-system/playbooks/virtmanager/templates/egress-preseed.cfg.j2`).

## Guest configs are pushed, not pulled

`vm-deploy vxdev|vxbuild` (on work) builds `homeConfigurations."vx@<guest>"` from
the signed tip of `main`, copies it into the guest over ssh, and activates it
there; the guest needs Nix (`trusted-users = root vx`) but no checkout and no
egress for it. `--unverified <flake>` pushes a local tree instead.

## vxbuild: the build VM behind its own proxy (work)

`ssh vxbuild` (`192.168.125.10`, isolated network `vxbuild`). Its proxy is
`vmguard-vxbuild`, which decrypts nothing and adds no credential: HTTPS is
tunnelled to the hosts on its allowlist and plain HTTP is GET/HEAD only
(`modules/vmguard/NOTES.md` 73, 78). Each tunnel is logged as `TUNNEL`. While
observing:

```
sudo jq -r 'select(.kind=="OBSERVE") | .host' /var/lib/vmguard-vxbuild/requests.log | sort | uniq -c | sort -rn
```

Guest side, set up by hand like vxdev's minus the CA: `/etc/profile.d/vmguard.sh`,
the apt proxy, and the nix-daemon proxy drop-in, all naming `192.168.125.1:8080`.
`gh` there is signed in with a fine-grained token that can only read public
repos (`gh auth login --with-token`); T3 Code's PR views use it too.

### Getting work out of vxbuild

vxbuild can't push. Commit there, and work's `vx-bundle` timer (every minute,
`home/vx-bundle.nix`) brings every branch with commits GitHub doesn't have to
vxdev as `vxbuild/<branch>` in the same repo under `~/code`. Review and push
from vxdev:

```
git log -p origin/main..vxbuild/<branch>
git switch -c <branch> vxbuild/<branch> && git push -u origin <branch>
```

Commits arrive exactly as made, with vxbuild's TPM signature. `vx-bundle
--force` resends now; `journalctl --user -u vx-bundle` shows what moved. The
repos it covers are every clone under `~/code` on vxbuild that vxdev also has.

The import also adds a `vxbuild` remote to the vxdev repo so tools list those
branches. Its URL never resolves, so `git fetch vxbuild` and `git pull` on a
branch tracking it fail; `remote.pushDefault` is set to `origin` so pushes work.

## VMGuard: the vxdev VM's egress proxy (work)

The vxdev guest sits on an isolated libvirt network (`vmguard`) with no route
off its own subnet. `modules/vmguard.nix` runs the mitmproxy-based egress
gate that is its *only* way out: reads flow, writes are pinned to specific orgs,
a host-side GitHub PAT is injected so the guest never holds a credential, and
anything unrecognized is denied and logged. `modules/vmguard/` holds the
policy addon, its offline tests, and `NOTES.md` -- the rationale for every rule
in it, which is what to read before widening anything.

Only `work` imports the module, not `hosts/common.nix`. The guest's proxy is
`192.168.124.1:8080` on `virbr-guard`.

The service is declarative. Three things are not -- a git repo is the wrong
place for the first two, and NixOS has no declarative option for the third --
and the service will not work without them. All are per-host:

1. **`/etc/vmguard/secrets.env`** -- root-owned `0600`, `GH_PAT` and optionally
   `CIRCLE_TOKEN`. Copy `modules/vmguard/secrets.env.template` and fill it
   in. Without this the unit fails to start at all (`EnvironmentFile`).

2. **`/var/lib/vmguard/mitmproxy-conf/`** -- the MITM CA, private key included.
   On a host doing this for the first time, let mitmproxy generate one on the
   empty confdir and install the resulting `mitmproxy-ca-cert.pem` into that
   host's guest's trust store. From then on it has to be **preserved, never
   regenerated**: the guest's trust store contains that exact CA, so a fresh one
   leaves the service looking perfectly healthy while every TLS-bumped
   connection inside the guest fails with no obvious cause. Restore the old
   directory, `chown -R vmguard:vmguard` it, and restart. The two hosts' CAs are
   separate keys and are not copied between machines -- a guest is paired with
   the CA of the machine it runs on.

3. **The `vmguard` libvirt network, and the guest's NIC on it.** An isolated
   net (no `<forward>`) on `192.168.124.0/24`, bridge `virbr-guard`, with a
   static DHCP reservation for the guest's MAC at `192.168.124.179` -- the
   address `hosts/<host>/configuration.nix` names. Until it exists the unit's
   `preStart` waits 60s for `192.168.124.1` to appear and then fails with that
   as the reason. `modules/vmguard/NOTES.md` items 6-7 are the original
   walkthrough; moving a guest's NIC off `default` onto it is the last step,
   and it is what actually cuts off direct egress.

The guest half is not managed from here at all -- it lives in the VM's disk
image: the CA in its trust store, `/etc/profile.d/vmguard.sh` (bash),
`~/.config/fish/conf.d/vmguard.fish` (fish, and `vx`'s shell *is* fish, so this
is the one that matters interactively), and `/etc/apt/apt.conf.d/00-vmguard-proxy`
(`sudo` strips proxy env, so apt needs its own). Those proxy variables are the
only egress path there is; commenting them out looks exactly like a broken
network.

### Changing the policy

Edit `modules/vmguard/egress_filter.py`, run the tests, then apply. That is the
whole deploy -- the addon is staged into the Nix store by `vmguard.nix` and the
unit's `ExecStart` names that store path, so an edit changes the path, which
changes the unit, which makes the switch restart the service.

```
cd modules/vmguard
nix-shell -p python3 --run 'GH_PAT=dummy VMGUARD_DENYLOG=/tmp/t.log python3 tests/test_filter.py'
cd ../.. && ./apply.sh                       # sudo nixos-rebuild switch --flake .#<this host>
systemctl show vmguard-github -p ExecStart --value | grep -o 'egress_filter[^ ]*'
```

The policy is one file shared by the `vmguard` (vxdev) and `vmguard-vxbuild`
instances, so one switch on work updates both.

The tests are offline (they stub mitmproxy and mock the org resolver) and need a
dummy `GH_PAT` only because the addon reads it at import. `tests/test_vxbuild.py`
runs the same way and needs no `GH_PAT`. The last line confirms
the running service picked up the new store path; compare it against
`nix eval --raw '.#nixosConfigurations.<host>.config.systemd.services.vmguard-github.serviceConfig.ExecStart'`.

Read `modules/vmguard/NOTES.md` before widening anything -- it carries the
rationale for every rule, and the deny log is the evidence a new rule should be
built from.

### Operating it

Run these on work; `ssh vxdev` reaches the guest from any machine.

The host has no system `python3` and no `just`; commands needing python go
through `nix-shell -p python3`.

```
systemctl status vmguard-github                     # is it up?
ss -ltn | grep 192.168.124.1:8080                   # is it listening?
sudo journalctl -u vmguard-github -n 50             # service log (crashes, addon tracebacks)
tail -n 30 /var/lib/vmguard/requests.log            # the request/deny log
```

**What got denied** -- the first thing to run when something in the guest "has no
network". Hosts are collapsed and counted, with the noise we block on purpose
filtered out (datadog telemetry, mcp-proxy, and loopback polls that should never
have reached the proxy -- NOTES 15):

```
tail -n 1000 /var/lib/vmguard/requests.log | grep '"kind": "DENY"' \
  | grep -oP '"host": "\K[^"]+' \
  | grep -viE 'datadoghq|mcp-proxy|^localhost$|^127\.0\.0\.1$|^::1$' \
  | sort | uniq -c | sort -rn
```

Same thing but only since the last restart, so stale pre-fix entries don't
muddy the picture after a deploy:

```
awk -F'"' -v t="$(date -d "$(systemctl show vmguard-github -p ActiveEnterTimestamp --value)" +%Y-%m-%dT%H:%M:%S)" \
    '/"kind": "DENY"/ && $4 >= t' /var/lib/vmguard/requests.log \
  | grep -oP '"host": "\K[^"]+' | sort | uniq -c | sort -rn
```

**The audit trail** -- every allowed write: pushes, PR/issue/merge mutations, the
CircleCI rerun, and anything that went out through an `OPEN_HOSTS` entry:

```
tail -n 1000 /var/lib/vmguard/requests.log | grep '"kind": "WRITE"'
```

**Denied GraphQL mutations**, grouped by the op and org that caused them -- what to
read when deciding whether to widen `MUTATION_ALLOW`:

```
cd modules/vmguard && nix-shell -p python3 --run './gql-denies.py'
```

**The guest's Claude credential expiry** (runs in the guest, over ssh):

```
ssh vxdev python3 < modules/vmguard/check-creds.py
```

**Rotating a credential.** `secrets.env` is deliberately outside the repo and
outside the store, so a switch never touches it. Edit it as root, then restart:

```
sudoedit /etc/vmguard/secrets.env && sudo systemctl restart vmguard-github
```

**Log rotation** is declarative (`services.logrotate` in `vmguard.nix`: daily,
30 kept, forced at 100M). There is no `/etc/logrotate.d` on NixOS -- the config
is a store path -- so to force a rotation now, run the timer's service:

```
sudo systemctl start logrotate.service
```

### A note on the old Fedora tooling

This setup was ported from a Fedora install where it was a hand-rolled venv in
`/opt` plus a unit dropped in `/etc/systemd/system`, driven by a `Justfile`. That
Justfile was deleted in the NixOS port: `just` and `python3` are not installed
here, every path it referenced (`artifacts/`, `install-host.sh`, `guest-setup.sh`,
`mitmproxy-conf/`, `/opt/vmguard`) is gone, and its `deploy` recipe would have
overwritten `/etc/systemd/system/vmguard-github.service` -- which NixOS now owns
as a symlink into the store -- and quietly fought the next switch. Its useful
recipes are the commands above. Its one-time install steps (`net-up`, `install`,
`firewall-open`, `logrotate-install`) are now declared in `vmguard.nix`, and the
guest-side steps (`guest-setup`, `move-nic`) were done once and live in the VM's
disk image. `NOTES.md` keeps the full Fedora-era record.

## Moving files in and out of the vxdev VM

The guest is assumed compromised, so the rule for file transfer is about who
initiates: anything *the host* starts over the SSH connection it already holds
is fine in either direction, and nothing may give the guest a channel it can
drive itself (a writable share into the host, guest-to-host SSH, a shared SPICE
clipboard). `home/desktop/vx-files.nix` is the host side of that; the shares
below live in libvirt's state and the guest's fstab, because NixOS has no
declarative libvirt domains.

**Out of the guest.** `vx-mount` puts the guest's home at `~/vx`, read-only,
over sshfs under a user service (`vx-umount` drops it). From there Loupe opens a
built PNG, a browser file picker can attach one to Slack, and `wl-copy` works on
it. Not an automount: autofs needs CAP_SYS_ADMIN and the user manager rejects
such units, and a system-level fstab entry would run sshfs as root without this
user's ssh config or key. Not started at login: the guest is often off, and a
retry loop against a touch-only key is a YubiKey blinking for nobody. For the
one-image case, `vxclip <path>` reads a guest file straight onto the clipboard
with its MIME type (paste into Slack), and `vxopen <path>` copies it into
`~/vx-stage/` and opens it. Neither needs the mount.

**Into the guest.** `~/vx-inbox` on the host is a fourth virtiofs share, read-only
in the guest at `/vx/inbox`, next to the three repo shares. `vxget <url>` downloads
on the host into it, for the file the egress proxy would refuse; `vxpush <file>`
copies local files there. The share is the whole mechanism, so a browser can
also just download into `~/vx-inbox`. If a download *source* recurs, add a
GET-only allow to `modules/vmguard/egress_filter.py` with a NOTES.md entry
rather than reaching for the inbox every time.

Adding the inbox share to a guest that lacks it (done for vxdev 2026-10-01):

```
# host: attach the share. --live works (libvirt 12 / QEMU 11 hotplug virtiofs),
# --config persists it; the source dir must exist or the domain will not start,
# which is why home/desktop/vx-files.nix creates it.
cat > /tmp/inbox.xml <<'XML'
<filesystem type='mount' accessmode='passthrough'>
  <driver type='virtiofs'/>
  <source dir='/home/brian/vx-inbox'/>
  <target dir='inbox'/>
  <readonly/>
</filesystem>
XML
virsh attach-device vxdev /tmp/inbox.xml --live --config

# guest: same options as the other three shares; nofail so a host without the
# share still boots the image.
sudo mkdir -p /vx/inbox
echo 'inbox         /vx/inbox                 virtiofs  ro,nosuid,nodev,noexec,nofail  0 0' | sudo tee -a /etc/fstab
sudo systemctl daemon-reload && sudo mount /vx/inbox
```

Files written by uid 1000 on the host show up in the guest owned by whatever
name the guest gives that uid (`vx-services`, currently). Cosmetic: they are
world-readable, which is what the guest needs.
