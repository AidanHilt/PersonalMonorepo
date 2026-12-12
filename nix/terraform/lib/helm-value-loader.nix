{
  lib,
  inputs,
  pkgs,
  ...
}:

{
  loadMergedValues =
    valuesFile:
    let
      # Charts live in two places under `kubernetes/helm-charts/`: cluster-resource
      # charts (`k8s-resources/`, the historical home of every helm-linked module) and
      # application charts (`applications/`). A module that needs an application
      # chart's values (rclone-bridge reads its `rcloneBridge.remote`) resolves it the
      # same way instead of hardcoding a copy.
      k8sResourcesPath =
        inputs.personalMonorepo + "/kubernetes/helm-charts/k8s-resources/${valuesFile}/values.yaml";
      applicationsPath =
        inputs.personalMonorepo + "/kubernetes/helm-charts/applications/${valuesFile}/values.yaml";
      valuesFilePath =
        if builtins.pathExists k8sResourcesPath then k8sResourcesPath else applicationsPath;

      valuesJson = pkgs.runCommand "values.json" { } ''
        ${pkgs.yq-go}/bin/yq -o=json ${valuesFilePath} > $out
      '';

      values = builtins.fromJSON (builtins.readFile valuesJson);

      configDataDir = inputs.personalMonorepo + "/kubernetes/argocd/configuration-data";

      subDirs = lib.filterAttrs (_: type: type == "directory") (builtins.readDir configDataDir);

      # For each subdir: load master-stack.yaml if present, merge with base values
      loadMerged =
        dirName: _:
        let
          masterStackPath = configDataDir + "/${dirName}/master-stack.yaml";
        in
        if builtins.pathExists masterStackPath then
          let
            masterStackJson = pkgs.runCommand "master-stack-${dirName}.json" { } ''
              ${pkgs.yq-go}/bin/yq -o=json ${masterStackPath} > $out
            '';
            masterStackValues = builtins.fromJSON (builtins.readFile masterStackJson);
          in
          lib.recursiveUpdate values masterStackValues # masterStackValues wins on conflict
        else
          values;

      mergedValues = (builtins.mapAttrs loadMerged subDirs) // {
        original = values;
      };

    in
    mergedValues;
}
