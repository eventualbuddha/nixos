# Standalone home-manager for `vx`: the Debian 12 VM that vxsuite is built in.
#
# Not a NixOS host -- vxsuite's dev environment is deliberately Debian, to match
# what VotingWorks ships on, and several parts of the repo assume it (a
# `sudo apt install` in apps/pollbook/backend/Makefile, `lsb_release -cs` in the
# scan backends, and playwright's postinstall, which downloads an FHS-linked
# Chromium and shells out to apt for its system libraries). So this imports
# home/core only: the portable half that has no NixOS modules and no graphical
# session behind it.
#
# What nix is here for is the thing Debian 12 is bad at: current tools on an old
# libc. Debian 12 ships glibc 2.36, and neovim's own releases now need newer, so
# nvim was being built from source and symlinked out of a build tree at
# ~/code/3rd-party/neovim/build/bin/nvim -- one `git clean` away from no editor.
# A nix-built neovim links the store's own glibc (2.42) rather than Debian's, so
# it just runs.
#
# Apply with:
#   nix run home-manager/master -- switch --flake ~/nixos#vx@vxdev
{
  pkgs,
  lib,
  config,
  inputs,
  ...
}:

let
  # What T3's units need from 20-vmguard.fish, since user services don't get it.
  t3ProxyEnv = [
    "HTTP_PROXY=http://192.168.124.1:8080"
    "HTTPS_PROXY=http://192.168.124.1:8080"
    "http_proxy=http://192.168.124.1:8080"
    "https_proxy=http://192.168.124.1:8080"
    "NO_PROXY=localhost,127.0.0.1,::1"
    "no_proxy=localhost,127.0.0.1,::1"
    "NODE_USE_ENV_PROXY=1"
    "NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt"
  ];
in
{
  imports = [
    ../../home/core
    # moshi-hook is wanted here and on work, but not on judy -- so it is
    # imported per-host rather than living in home/core or home/desktop.
    ../../home/moshi.nix
    # vite-plus: vxdev only, because its managed node/pnpm runtimes are musl
    # builds that cannot exec on NixOS. See the header of that file.
    ../../home/vite-plus.nix
    # proj -- the dashboard, the fish function that wraps it, the completions
    # and the prompt segment. vxdev only.
    inputs.proj.homeModules.default
    # The guest's t3code.service never updates itself either.
    ../../home/t3-update.nix
  ];

  home = {
    username = "vx";
    homeDirectory = "/home/vx";
    stateVersion = "25.05";

    # Turborepo phones home to telemetry.vercel.com on every task, and the
    # vmguard proxy denies it -- correctly, since it is an outbound POST channel
    # and the gate exists to stop those. The problem is not the denial but the
    # volume: 4055 of the 4153 deny records in the log on 2026-09-03 were this
    # one endpoint, which buries the denies that mean a tool is actually broken.
    # Filtering it out of the deny-log queries (as README does for datadog)
    # treats the symptom; not sending it is the fix, and turbo has a documented
    # switch for exactly this. See NOTES 50.
    sessionVariables.TURBO_TELEMETRY_DISABLED = "1";

    # `t3` on PATH. T3 Code installs no CLI here: the desktop app on work
    # copies its server into ~/.t3/runtime/versions/<version>/ over SSH, and a
    # new app version adds a new directory. So this is a wrapper that runs the newest one,
    # not a link to a version, which would break on the next T3 update.
    #
    # In ~/.local/bin beside claude and codex, the other tools that update
    # themselves outside nix. `force` because the first copy was written by
    # hand (2026-11-20) while the guest's checkout of this repo was behind;
    # a switch replaces it with this one without complaining about a clobber.
    file.".local/bin/t3" = {
      force = true;
      executable = true;
      text = ''
        #!/bin/sh
        # Managed by ~/nixos (hosts/vxdev/home.nix): runs the newest T3 server.
        dir="$HOME/.t3/runtime/versions"
        latest=$(ls -1 "$dir" 2>/dev/null | sort -V | tail -n 1)
        if [ -z "$latest" ] || [ ! -x "$dir/$latest/t3" ]; then
          echo "t3: no T3 server in $dir; connect from the T3 Code app once to install it." >&2
          exit 127
        fi
        exec "$dir/$latest/t3" "$@"
      '';
    };
  };

  programs.home-manager.enable = true;

  # User services don't read /etc/profile.d/vmguard.sh, so the proxy that is
  # the guest's only route out has to be given to moshi-hook explicitly.
  systemd.user.services.moshi-hook.Service.Environment = [
    "HTTP_PROXY=http://192.168.124.1:8080"
    "HTTPS_PROXY=http://192.168.124.1:8080"
    "NO_PROXY=localhost,127.0.0.1,::1"
  ];

  # The guest's T3 server runs as t3code.service (from `t3 service install`), so
  # it is up after a reboot whether or not the desktop app on work is; the app
  # attaches to it over SSH. T3 owns and rewrites the unit, so this drop-in only
  # adds the proxy, plus 20-vmguard.fish's Copilot placeholder for the agents
  # T3 spawns.
  xdg.configFile."systemd/user/t3code.service.d/vmguard.conf".text = ''
    [Service]
    ${lib.concatMapStringsSep "\n" (e: "Environment=${e}") t3ProxyEnv}
    Environment=COPILOT_GITHUB_TOKEN=github_pat_vmguard_placeholder_swapped_in_host_side
  '';
  systemd.user.services.t3-update.Service.Environment = t3ProxyEnv;

  # Loopback only: work's vx-t3-forward is the one way in (home/vx-t3.nix).
  # T3 owns service.env and `t3 up` can turn LAN back on, so this re-asserts it;
  # a change takes effect on the service's next restart.
  home.activation.t3NoLan = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    env="${config.home.homeDirectory}/.t3/service.env"
    if [ -f "$env" ] && ${pkgs.gnugrep}/bin/grep -q '^T3CODE_LAN=true$' "$env"; then
      run ${pkgs.gnused}/bin/sed -i 's/^T3CODE_LAN=true$/T3CODE_LAN=false/' "$env"
    fi
  '';

  # Make the nix fish the login shell.
  #
  # On judy and work this is one line of NixOS (`users.users.brian.shell`), but
  # standalone home-manager owns nothing outside $HOME, so it cannot touch
  # /etc/passwd. The result was two fishes: `programs.fish.enable` put 4.8.1 in
  # the profile and generated ~/.config/fish/config.fish, while /etc/passwd
  # still pointed at Debian's /usr/bin/fish (3.6.0). Both read the same
  # generated config, so the prompt and aliases looked identical and the
  # version gap was invisible -- the outer shell was 3.6.0 and typing `fish`
  # inside it got you 4.8.1.
  #
  # So: do the privileged bit from activation, which is only tolerable because
  # this box has passwordless sudo (/etc/sudoers.d/vx). `sudo -n` so a machine
  # that ever loses that fails fast and visibly instead of hanging activation
  # on a password prompt nobody is watching.
  #
  # ~/.nix-profile/bin/fish rather than a ${pkgs.fish} store path, deliberately:
  # a store path would rewrite /etc/passwd on every fish update and leave
  # /etc/shells accumulating dead entries, and it would pin the login shell to
  # one generation. The profile symlink follows whatever generation is current.
  # The trade is that `nix-collect-garbage -d` plus a broken generation could
  # leave the login shell dangling; recover with `ssh vx -t /bin/bash`.
  home.activation.setLoginShell = lib.hm.dag.entryAfter [ "writeBoundary" ] (
    let
      shell = "${config.home.homeDirectory}/.nix-profile/bin/fish";
    in
    ''
      if [ "$(/usr/bin/getent passwd "${config.home.username}" | ${pkgs.coreutils}/bin/cut -d: -f7)" != "${shell}" ]; then
        # chsh as root ignores /etc/shells, but other things that read it do
        # not, so keep it listed as a valid login shell either way.
        if ! ${pkgs.gnugrep}/bin/grep -qxF "${shell}" /etc/shells; then
          echo "${shell}" | run /usr/bin/sudo -n /usr/bin/tee -a /etc/shells > /dev/null
        fi
        run /usr/bin/sudo -n /usr/bin/chsh -s "${shell}" "${config.home.username}"
      fi
    ''
  );

  # Turn off password authentication in the guest's sshd.
  #
  # Same shape and the same justification as setLoginShell above: a root-owned
  # file under /etc, which standalone home-manager cannot own, written from
  # activation because this box has passwordless sudo. The alternative is a
  # file hand-written into the VM's disk image, which puts it in the same
  # bucket as the vmguard guest side -- real configuration, recorded nowhere --
  # and emptying that bucket is most of why this file exists.
  #
  # An activation step rather than a step in bootstrap-vm.sh, deliberately.
  # Bootstrap runs once; this is re-asserted on every switch, so a hand-edit or
  # a Debian package upgrade that restores a stock config gets undone rather
  # than quietly persisting.
  #
  # BOTH settings, not just PasswordAuthentication: sshd here has `UsePAM yes`,
  # and keyboard-interactive reaches PAM's password stack by a separate path,
  # so setting only the first leaves a working password prompt behind.
  #
  # Guarded on authorized_keys being non-empty. This is the one step in this
  # file that can lock you out of the machine it runs on, and a guest with no
  # key installed would be reachable only over `virsh console vxsuite` from
  # work. Declining to remove the only working auth method is far cheaper than
  # that recovery, and the guard makes a fresh-VM bootstrap ordering mistake a
  # no-op instead of a lockout.
  #
  # `sshd -t` before reloading, and reload rather than restart: a bad config
  # that takes sshd down, or a restart that drops the session activation is
  # running inside, are both worse outcomes than the change not landing. If the
  # test fails the drop-in is removed again, so the box is never left with a
  # config sshd would refuse on its next start.
  home.activation.disableSshPasswordAuth = lib.hm.dag.entryAfter [ "writeBoundary" ] (
    let
      dropIn = "/etc/ssh/sshd_config.d/10-no-password-auth.conf";
      # Built without a trailing newline so the comparison against `$(cat ...)`
      # -- which strips one -- is an equality test rather than always true.
      content = lib.concatStringsSep "\n" [
        "# Managed by hosts/vxdev/home.nix; edits are reverted on the next switch."
        "PasswordAuthentication no"
        "KbdInteractiveAuthentication no"
      ];
    in
    ''
      if [ ! -s "${config.home.homeDirectory}/.ssh/authorized_keys" ]; then
        echo "disableSshPasswordAuth: ~/.ssh/authorized_keys is missing or empty -- leaving password auth on."
      elif [ "$(${pkgs.coreutils}/bin/cat "${dropIn}" 2>/dev/null)" != ${lib.escapeShellArg content} ]; then
        ${pkgs.coreutils}/bin/printf '%s\n' ${lib.escapeShellArg content} \
          | run /usr/bin/sudo -n /usr/bin/tee "${dropIn}" > /dev/null
        if run /usr/bin/sudo -n /usr/sbin/sshd -t; then
          run /usr/bin/sudo -n /usr/bin/systemctl reload ssh
        else
          run /usr/bin/sudo -n /usr/bin/rm -f "${dropIn}"
          echo "disableSshPasswordAuth: sshd rejected the drop-in; removed it and left sshd untouched." >&2
        fi
      fi
    ''
  );

  # Purple prompt on the VM. home/core/shell.nix sets the stock tokyo-night
  # preset for every machine; this overrides just the colors with VotingWorks
  # purple, so the vxsuite VM's terminals are distinguishable from judy's and
  # work's at a glance. See the header of the toml for where the colors come
  # from.
  # The theme comes from the shared preset file; the project segment is spliced
  # in here rather than edited into that file, so the invariant its header
  # documents -- that a diff of the two tokyo-night files is exactly the theme --
  # keeps holding. proj's own module defines `custom.proj`; where it goes in the
  # prompt is this host's call, and only this host imports proj.
  #
  # It rides in the same purple block as $directory rather than getting a block
  # of its own: no extra powerline separators, and it reads as one unit, which is
  # what it is -- where you are, then where in it.
  programs.starship.settings =
    let
      base = fromTOML (builtins.readFile ../../home/core/starship-tokyo-night-vx.toml);
    in
    base
    // {
      # Two edits to the preset's format, both here rather than in the theme
      # file, so the invariant that file's header documents -- a diff of the two
      # tokyo-night presets is exactly the theme -- keeps holding. judy and work
      # share that preset and want the segments this drops.
      format =
        builtins.replaceStrings
          [
            "$directory"
            # Language versions and the clock. On this VM the versions are a
            # constant -- one repo, one toolchain, pinned by the flake -- so they
            # are five segments that never say anything, and the clock is in the
            # status bar already. Dropping them closes the powerline straight
            # off the git segment. The separator is written literally rather
            # than as an escape: Nix has no \uXXXX, so "\ue0b4" is the five
            # characters u-e-0-b-4 and the pattern silently never matches.
            "[](fg:#362c4b bg:#241e33)$nodejs$bun$rust$golang$php[](fg:#241e33 bg:#1f1a2b)$time[ ](fg:#1f1a2b)"
          ]
          [
            "\${custom.proj}$directory"
            "[ ](fg:#362c4b)"
          ]
          base.format;
    };

  # Let home-manager own bash too, so this VM's shell environment comes from the
  # flake whichever shell is in use. fish has been fully declared for a while;
  # bash was the last hand-written surface, and it was carrying four lines that
  # had quietly become redundant plus two that had not.
  #
  # What the hand-written files were still doing, and what happens to each:
  #
  #   ~/.local/bin on PATH        kept -- now via home.sessionPath (declared in
  #                               home/core/claude-code.nix), which home-manager
  #                               writes into hm-session-vars.sh and this module
  #                               finally sources. Without it `claude` and
  #                               `moshi-hook` are simply missing: they are the
  #                               two tools nix bootstraps rather than packages.
  #   vmguard proxy               kept, below. /etc/profile.d is read by login
  #                               shells only, so ~/.bashrc is the only thing
  #                               covering non-login interactive ones -- without
  #                               it those shells have no egress at all.
  #   . ~/.vite-plus/env          dropped. vite-plus and its proxies (node,
  #   . ~/.cargo/env              pnpm, ...) and rustup now come from
  #                               home/core/dev-tools.nix, so these only served
  #                               to prepend the old self-installed copies ahead
  #                               of the nix ones. Removing them is what makes
  #                               bash resolve them the way fish already does.
  #   ~/bin, ~/.bash_aliases      Debian defaults guarding paths that do not
  #                               exist here; home-manager does not recreate
  #                               them and nothing notices.
  #
  # ~/.nix-profile/bin itself needs no help here, unlike in fish: the nix
  # installer put a nix-daemon.sh source line in /etc/bash.bashrc and
  # /etc/profile.d/nix.sh, which covers non-login and login bash respectively.
  programs.bash = {
    enable = true;

    # bashrcExtra rather than initExtra: this needs to apply to every bash, not
    # just interactive ones, since a non-interactive shell that reaches the
    # network needs the proxy just as much.
    bashrcExtra = ''
      # Egress from this guest goes through the vmguard proxy on its host. The
      # fish half of this is hosts/vxdev/fish/20-vmguard.fish; guest-setup.sh
      # writes the file being sourced.
      [ -f /etc/profile.d/vmguard.sh ] && . /etc/profile.d/vmguard.sh

      # hm-session-vars.sh carries home.sessionPath (~/.local/bin, i.e. claude
      # and moshi-hook) and EDITOR/VISUAL, but home-manager sources it only from
      # ~/.profile -- which non-login interactive shells never read. Without
      # this, `claude` is missing in exactly those shells and present in login
      # ones, which is a miserable thing to debug. The script self-guards on
      # __HM_SESS_VARS_SOURCED, so sourcing it from both places is a no-op the
      # second time.
      . "${config.home.profileDirectory}/etc/profile.d/hm-session-vars.sh"
    '';

    # Debian's stock ~/.profile sources ~/.bashrc when the shell is bash;
    # home-manager's generated one does not. Without this a login shell gets
    # hm-session-vars and nothing else -- no prompt, no completions, no direnv,
    # no zoxide -- while non-login interactive shells get all of it, which is a
    # confusing split to debug. This restores what Debian did.
    #
    # The PATH block before it is for login shells started *from* fish -- which
    # is every `ssh vx '<cmd>'`, since fish is the login shell and runs the
    # command string. fish exports __ETC_PROFILE_NIX_SOURCED and
    # __HM_SESS_VARS_SOURCED, then Debian's /etc/profile resets PATH
    # unconditionally, and both scripts see their guard and return without
    # putting anything back. The result is a `sh -lc` with neither nix nor
    # ~/.local/bin on PATH, which is what broke T3 Code's remote provider check
    # (`sh -lc "command -v claude"`). The nix profile missing from PATH is the
    # tell that this happened, so only then are the guards cleared and both
    # re-sourced: nix first, so hm's sessionPath lands ahead of it.
    profileExtra = ''
      case ":$PATH:" in
        *":$HOME/.nix-profile/bin:"*) ;;
        *)
          unset __ETC_PROFILE_NIX_SOURCED __HM_SESS_VARS_SOURCED
          [ -e /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ] \
            && . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
          . "${config.home.profileDirectory}/etc/profile.d/hm-session-vars.sh"
          ;;
      esac

      if [ -n "$BASH_VERSION" ] && [ -f "$HOME/.bashrc" ]; then
        . "$HOME/.bashrc"
      fi
    '';
  };

  # This VM's fish configuration, all of it. What used to be a pile of
  # hand-copied files in ~/.config/fish/conf.d is now declared here, so a
  # rebuilt guest gets the same shell without anyone remembering what was in
  # that directory. The shared half -- aliases, prompt, vi bindings, zoxide --
  # comes from home/core/shell.nix; these are the parts that are specific to
  # this machine.
  #
  # Kept as real .fish files under hosts/vxdev/fish/ rather than inline Nix
  # strings: fish is full of `$` and these scripts are long enough that
  # escaping them into '' '' blocks would cost more than the indirection, and
  # this way they stay syntax-highlighted and directly editable.
  #
  # The numeric prefixes are load order, which matters -- see the comments in
  # each file.
  xdg.configFile = {
    "fish/conf.d/00-nix-profile-path.fish".source = ./fish/00-nix-profile-path.fish;
    "fish/conf.d/10-vendor-tools.fish".source = ./fish/10-vendor-tools.fish;
    "fish/conf.d/20-vmguard.fish".source = ./fish/20-vmguard.fish;
  };

  # `proj` -- the function, its completions and the 30-proj-cargo.fish snippet
  # -- comes from its own repo's home-manager module, imported at the top of
  # this file.
  programs.proj.herdr.enable = true;
  # Replaces the hand-written copy this was taken from.
  xdg.configFile."herdr/config.toml".force = true;

  # Everything that was in ~/.gitconfig, which guest-setup.sh and hand-editing
  # built up over the life of this VM. home-manager writes ~/.config/git/config,
  # and git reads BOTH globals with ~/.gitconfig winning -- so leaving that file
  # in place would silently shadow every setting below. It gets moved aside when
  # this config is first switched to.
  programs.git.settings = {
    user.email = "brian@voting.works"; # commits from this VM are work commits
    init.defaultBranch = "main";
    core = {
      editor = "nvim";
      autocrlf = "input";
    };
    pull.rebase = true;
    rebase = {
      autoStash = true;
      autoSquash = true;
    };
    push = {
      autoSetupRemote = true;
      default = "simple";
    };
    fetch = {
      prune = true;
      pruneTags = false;
    };
    merge.conflictStyle = "zdiff3";
    diff = {
      algorithm = "histogram";
      colorMoved = "default";
    };
    branch.sort = "-committerdate";
    tag.sort = "version:refname";
    rerere.enabled = true;
    help.autocorrect = "prompt";

    # Egress from this guest goes through the vmguard proxy on the host; nothing
    # reaches the internet directly.
    http.proxy = "http://192.168.124.1:8080";

    # No SSH egress to GitHub from here -- the proxy only carries HTTPS -- so
    # rewrite the SSH form of every votingworks remote to HTTPS. Note this is
    # the reverse of what vxsuite's docs/development.md suggests, which assumes
    # a VM that can reach github.com over SSH directly.
    url."https://github.com/".insteadOf = "git@github.com:";

    # The guest carries no git credentials of its own beyond the gh token; an
    # empty top-level helper stops git falling back to any system helper, while
    # the per-host entries in home/core/git.nix still route GitHub through
    # `gh auth git-credential`. Those now point at the nix-provided gh rather
    # than /usr/bin/gh, which is what ~/.gitconfig had.
    credential.helper = "";
  };

  # No YubiKey reaches this guest, so it signs with an ECDSA key sealed to the
  # VM's virtual TPM: usable by anything in the guest, but not copyable out of
  # it. Generated with:
  #   ssh-tpm-keygen -C "brian@voting.works git signing (vxsuite vTPM)" -f ~/.ssh/id_ecdsa.tpm -N ""
  # (then renamed to ~/.ssh/id_ecdsa.{tpm,pub}) and registered as a Signing Key
  # on GitHub. The TPM is libvirt's swtpm (hosts/common.nix); vx is in `tss`.
  services.ssh-tpm-agent.enable = true;
  programs.git.signing.key = "/home/vx/.ssh/id_ecdsa.pub";
  # Points ssh-keygen at the TPM agent explicitly, since T3's user services
  # don't get the session's SSH_AUTH_SOCK.
  programs.git.settings.gpg.ssh.program = "${pkgs.writeShellScript "ssh-keygen-tpm" ''
    export SSH_AUTH_SOCK="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ssh-tpm-agent.sock"
    exec ${pkgs.openssh}/bin/ssh-keygen "$@"
  ''}";

}
