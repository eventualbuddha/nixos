{ lib, ... }:

let
  # One instructions file and one skills set, linked under each agent's own
  # name. Claude Code only reads CLAUDE.md, Copilot CLI only
  # copilot-instructions.md, Codex and Antigravity AGENTS.md.
  instructions = ./agent-instructions.md;

  instructionTargets = [
    ".claude/CLAUDE.md"
    ".codex/AGENTS.md"
    ".copilot/copilot-instructions.md"
    ".gemini/AGENTS.md"
  ];

  skillDirs = [
    ".claude/skills"
    ".codex/skills"
    ".copilot/skills"
  ];

  skillNames = lib.attrNames (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./agent-skills)
  );

  # Linked file by file (recursive) so each agent's skills directory stays a
  # real directory that can also hold skills installed by hand. `force`
  # replaces copies that were installed by hand before this module existed.
  skillFiles = lib.listToAttrs (
    lib.concatMap (
      dir:
      map (name: {
        name = "${dir}/${name}";
        value = {
          source = ./agent-skills + "/${name}";
          recursive = true;
          force = true;
        };
      }) skillNames
    ) skillDirs
  );

  instructionFiles = lib.genAttrs instructionTargets (_: {
    source = instructions;
    force = true;
  });
in
{
  home.file = instructionFiles // skillFiles;

  # Antigravity's read_file resolves symlinks before checking its path boundary
  # and denies targets under /nix/store, so copy real files into
  # ~/.gemini/config/skills instead of symlinking via home.file.
  home.activation.installGeminiSkills = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    skills_dir="$HOME/.gemini/config/skills"
    manifest="$skills_dir/.managed-skills"
    run mkdir -p "$skills_dir"

    if [ -f "$manifest" ]; then
      while IFS= read -r old_skill; do
        [ -n "$old_skill" ] || continue
        case "$old_skill" in
          */* | . | ..) continue ;;
        esac
        run rm -rf "$skills_dir/$old_skill"
      done < "$manifest"
    fi

    ${lib.concatMapStringsSep "\n" (name: ''
      run rm -rf "$skills_dir/${name}"
      run cp -RL "${./agent-skills + "/${name}"}" "$skills_dir/${name}"
      run chmod -R u+w "$skills_dir/${name}"
    '') skillNames}

    if [ -z "''${DRY_RUN:-}" ]; then
      printf '%s\n' ${lib.escapeShellArgs skillNames} > "$manifest"
    fi
  '';
}
