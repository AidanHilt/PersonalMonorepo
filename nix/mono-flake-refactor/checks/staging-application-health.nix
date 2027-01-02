{ pkgs, stagingApplicationHealthLua, ... }:
# The staging cluster's ArgoCD Application health customization is Lua
# embedded in the bootstrap-manifest string in
# modules/roles/nixos/server/staging-rke2.nix, where nothing else in this flake
# (or nix/scripts) would run it. This exercises the exact body the cluster
# receives -- sliced out by `stagingApplicationHealthLua` in snippets.nix --
# against stub Applications: an annotated child's reported health reaches the
# parent, an unannotated one reports Healthy and keeps its own status.
pkgs.runCommand "staging-application-health-check" { nativeBuildInputs = [ pkgs.lua5_2 ]; } ''
  cat > application-health.lua <<'LUA'
  ${stagingApplicationHealthLua}
  LUA
  cat > cases.lua <<'LUA'
  local chunk = assert(loadfile((...)))

  local function health(application)
    obj = application
    return chunk()
  end

  local function annotation(value)
    return { ["miura.io/wait-for-health"] = value }
  end

  local function annotated(status, message)
    return {
      metadata = { annotations = annotation("true") },
      status = { health = { status = status, message = message } },
    }
  end

  local off = "child health is not propagated to the parent Application"

  -- name, argument, expected status, expected message
  local cases = {
    { "annotated child reports Progressing", annotated("Progressing", "waiting"), "Progressing", "waiting" },
    { "annotated child reports Degraded", annotated("Degraded", "boom"), "Degraded", "boom" },
    { "annotated child reports Healthy", annotated("Healthy", ""), "Healthy", "" },
    {
      "annotated child without a status",
      { metadata = { annotations = annotation("true") } },
      "Progressing",
      "",
    },
    {
      "annotated child without a health status",
      { metadata = { annotations = annotation("true") }, status = { sync = { status = "Synced" } } },
      "Progressing",
      "",
    },
    {
      "unannotated child reports Healthy to the parent",
      { status = { health = { status = "Degraded", message = "boom" } } },
      "Healthy",
      off,
    },
    { "child without metadata", {}, "Healthy", off },
    { "child without annotations", { metadata = {} }, "Healthy", off },
    { "child opting out explicitly", { metadata = { annotations = annotation("false") } }, "Healthy", off },
  }

  local failures = 0
  for _, case in ipairs(cases) do
    local hs = health(case[2])
    if hs.status ~= case[3] or hs.message ~= case[4] then
      failures = failures + 1
      print(
        string.format(
          "not ok - %s: want %s/%s, got %s/%s",
          case[1],
          case[3],
          case[4],
          tostring(hs.status),
          tostring(hs.message)
        )
      )
    else
      print("ok - " .. case[1])
    end
  end

  local child = { status = { health = { status = "Degraded" } } }
  health(child)
  if child.status.health.status ~= "Degraded" then
    failures = failures + 1
    print("not ok - unannotated child keeps its own reported health")
  else
    print("ok - unannotated child keeps its own reported health")
  end

  if failures > 0 then
    print(string.format("%d case(s) failed", failures))
    os.exit(1)
  end
  print("all cases passed")
  LUA
  lua cases.lua application-health.lua
  touch $out
''
