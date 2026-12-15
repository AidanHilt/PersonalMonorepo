# llama.cpp's llama-server in router mode: the local model endpoint the pi
# sandbox dispatches low-level subagents to. Clients use
# http://big-boi-desktop.lan:8010/v1 as their base URL, present the bearer
# token held in the llama-server-key.age agenix secret, and address the model
# by the alias qwen3.5-35b-a3b.
#
# Router mode starts with no model loaded. Pull the one quant once, into the
# LLAMA_CACHE this unit keeps on /var/lib/llama-server:
#
#   curl -X POST http://localhost:8010/models \
#     -H "Authorization: Bearer $LLAMA_API_KEY" \
#     -H 'Content-Type: application/json' \
#     -d '{"model":"unsloth/Qwen3.5-35B-A3B-GGUF:Q3_K_S"}'
#
# Pull/load progress streams from GET /models/sse. The GGUF stays in
# LLAMA_CACHE, so this is a once-per-quant action, not once-per-boot.
#
# --parallel 1 is not negotiable for this model: llama-server allocates one
# recurrent-state buffer per parallel slot, and this hybrid GDN architecture
# drops from ~120 tok/s to ~9 tok/s on the RTX 5080 at the default of 4.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.llama-server;

  # nixpkgs builds llama-server as part of llama-cpp (LLAMA_BUILD_SERVER is
  # always on); CUDA is a per-instance package argument.
  llamaCpp = pkgs.llama-cpp.override { cudaSupport = true; };

  dataDir = "/var/lib/llama-server";

  # The API key never enters the store or the unit's command line as a literal:
  # systemd reads the agenix file into the credentials directory, and the
  # launcher hands it to llama-server.
  startScript = pkgs.writeShellScript "llama-server-start" ''
    set -euo pipefail

    api_key="$(cat "''${CREDENTIALS_DIRECTORY}/api-key")"

    exec ${lib.getExe' llamaCpp "llama-server"} \
      --host 0.0.0.0 \
      --port ${toString cfg.port} \
      --ctx-size ${toString cfg.contextSize} \
      --parallel 1 \
      --n-gpu-layers 99 \
      --flash-attn on \
      --cache-type-k q8_0 \
      --cache-type-v q8_0 \
      --jinja \
      --no-models-autoload \
      --models-dir ${dataDir}/models \
      --api-key "$api_key" \
      ${lib.escapeShellArgs cfg.extraFlags}
  '';
in
{
  options.services.llama-server = {
    enable = lib.mkEnableOption "the llama.cpp router for local subagent dispatch";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8010;
      description = "TCP port llama-server listens on (LAN clients address http://<host>:<port>/v1).";
    };

    contextSize = lib.mkOption {
      type = lib.types.int;
      default = 65536;
      description = "Context window per request (--ctx-size).";
    };

    extraFlags = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra llama-server flags, appended after the module's own.";
    };
  };

  config = lib.mkIf cfg.enable {
    # The socket owns the listening port; a first connection starts the
    # server, so nothing has to be running (or started over SSH) ahead of it.
    systemd.sockets.llama-server = {
      description = "llama.cpp llama-server socket";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ (toString cfg.port) ];
      socketConfig = {
        Accept = false;
        Service = "llama-server.service";
      };
    };

    systemd.services.llama-server = {
      description = "llama.cpp llama-server (CUDA, router mode)";
      requires = [ "llama-server.socket" ];
      after = [
        "network.target"
        "llama-server.socket"
      ];
      serviceConfig = {
        ExecStart = startScript;
        Restart = "on-failure";
        RestartSec = 5;
        KillSignal = "SIGINT";

        Environment = [ "LLAMA_CACHE=${dataDir}" ];
        StateDirectory = [
          "llama-server"
          "llama-server/models"
        ];
        LoadCredential = [ "api-key:${config.age.secrets.llama-server-key.path}" ];

        DynamicUser = true;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        # GPU access: the device nodes have to stay visible to the loader and
        # the CUDA driver.
        PrivateDevices = false;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        SystemCallArchitectures = "native";
      };
    };

    networking.firewall.allowedTCPPorts = [ cfg.port ];
  };
}
