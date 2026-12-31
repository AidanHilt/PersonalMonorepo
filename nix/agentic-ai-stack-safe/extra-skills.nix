{
  pkgs,
  agentSkills,
  skillsGolang,
  skillsKubernetes,
  skillsNixos,
}:

let
  inherit (pkgs) lib;

  agentLib = agentSkills.lib.agent-skills;

  sources = {
    golang = {
      path = skillsGolang;
      subdir = "skills";
    };

    nixos = {
      path = skillsNixos;
    };
  };

  catalog = agentLib.discoverCatalog sources;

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
    skills = { };
  };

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

  extraSkills = pkgs.runCommand "pi-extra-skills" { } ''
    mkdir -p "$out"
    cp -r --no-preserve=mode "${discoveredBundle}/." "$out/"
    cp -r --no-preserve=mode "${kubernetesSkill}/." "$out/"
  '';

in
extraSkills
