{
  pkgs,
  agentSkills, # the `agent-skills` flake input (Kyure-A/agent-skills-nix)
  skillsGolang, # samber/cc-skills-golang source (flake = false)
  skillsKubernetes, # LukasNiessen/kubernetes-skill source (flake = false)
  skillsNixos, # michalzubkowicz/nixos-management-skill source (flake = false)
}:

let
  inherit (pkgs) lib;

  agentLib = agentSkills.lib.agent-skills;

  # ---- sources ------------------------------------------------------------
  # UNVERIFIED: idPrefix is deliberately omitted for every source below,
  # per explicit instruction: prefer dropping it, since (a) the skill ids
  # pulled from cc-skills-golang (golang-code-style, golang-testing, ...)
  # already carry a `golang-` prefix in their own SKILL.md frontmatter
  # `name`, so they're unique without any added namespacing, and (b) pi
  # warns when a skill's bundled directory name doesn't equal its SKILL.md
  # frontmatter `name` -- if idPrefix nests/renames the output directory
  # (e.g. golang/golang-xxx instead of a flat golang-xxx/), that mismatch
  # would trip the warning. Re-verify directory names after `nix build`
  # and flatten/adjust here if idPrefix (or its absence) doesn't produce
  # the flat layout assumed below.
  sources = {
    golang = {
      path = skillsGolang;
      subdir = "skills";
    };

    # UNVERIFIED: nixos-management-skill's only skill, nixos-managing/, is
    # one level below the repo root (not at the root, and not under a
    # fixed subdir like "skills"). No `subdir` is passed here, relying on
    # discoverCatalog doing a recursive SKILL.md scan (per the plan's
    # description of the library) to find it there anyway.
    nixos = {
      path = skillsNixos;
    };
  };

  catalog = agentLib.discoverCatalog sources;

  # Curated skill selection -- see module header. Golang set matches the
  # cc-skills-golang "star" tier from RESEARCH-NOTES.md; nixos-managing is
  # nixos-management-skill's single skill.
  enable = [
    "golang-code-style"
    "golang-data-structures"
    "golang-database"
    "golang-design-patterns"
    "golang-documentation"
    "golang-error-handling"
    "golang-how-to"
    "golang-modernize"
    "golang-naming"
    "golang-refactoring"
    "golang-safety"
    "golang-testing"
    "golang-troubleshooting"
    "golang-security"
    "nixos-managing"
  ];

  allowlist = agentLib.allowlistFor {
    inherit catalog sources enable;
  };

  selection = agentLib.selectSkills {
    inherit catalog allowlist sources;
    # No per-skill transforms/overrides needed -- `enable` above is
    # sufficient to pick the exact skill set.
    skills = { };
  };

  # Bundle of every agent-skills-nix-discovered skill (golang + nixos).
  # Final skill directory names inside this bundle MUST equal each
  # SKILL.md frontmatter `name` (golang-xxx, nixos-managing) -- pi warns
  # on a name/dir mismatch. Verify directory names with `nix build
  # .#pi-extra-skills` and inspecting the result before relying on this.
  discoveredBundle = agentLib.mkBundle {
    inherit pkgs selection;
  };

  kubernetesSkill = pkgs.runCommand "pi-skill-kubernetes-skill" { } ''
    mkdir -p "$out/kubernetes-skill"
    cp "${skillsKubernetes}/SKILL.md" "$out/kubernetes-skill/SKILL.md"
    if [ -d "${skillsKubernetes}/references" ]; then
      cp -r "${skillsKubernetes}/references" "$out/kubernetes-skill/references"
    fi
  '';

  # ---- combined output ------------------------------------------------------
  # Same flat layout extra-extensions.nix uses: $out/<skill-name>/... for
  # every skill, ready to be copied straight into
  # ~/.pi-seed/agent/skills/<skill-name>/ by containers/pi/image.nix.
  extraSkills = pkgs.runCommand "pi-extra-skills" { } ''
    mkdir -p "$out"
    cp -r --no-preserve=mode "${discoveredBundle}/." "$out/"
    cp -r --no-preserve=mode "${kubernetesSkill}/." "$out/"
  '';

in
extraSkills
