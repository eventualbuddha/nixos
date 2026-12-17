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
    ".gemini/config/skills"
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
}
