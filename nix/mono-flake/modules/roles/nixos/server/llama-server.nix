# llama-swap in front of llama.cpp's llama-server: the local model endpoint the
# pi sandbox dispatches low-level subagents to. Clients use
# http://big-boi-desktop.lan:8010/v1 as their base URL, present the bearer
# token held in the llama-server-key.age agenix secret, and address the model
# by the alias qwen3.5-35b-a3b.
#
# llama-swap owns the listening port and serves requests from a llama-server
# child on a private loopback port, one child at a time. A request for a model
# that is not loaded swaps the child, and the per-model ttl unloads an idle one
# again, so VRAM is held only while something is actually being answered.
#
# The child pulls the GGUF itself (-hf, quant Q3_K_S) on first spawn, into
# LLAMA_CACHE under its StateDirectory: once per quant, not once per swap or
# per boot.
#
# The bearer token never reaches the store. systemd reads the agenix file into
# the credentials directory, and the wrapper behind the model's cmd passes it
# to llama-server as --api-key, so the child is what validates it: llama-swap
# forwards client Authorization headers unmodified. llama-server exempts its
# public endpoints (/health, /models) from that check, so llama-swap's probes
# of an authenticated child succeed.
#
# --parallel 1 is not negotiable for this model: llama-server allocates one
# recurrent-state buffer per parallel slot, and this hybrid GDN architecture
# drops from ~120 tok/s to ~9 tok/s on the RTX 5080 at the default of 4.
#
# GPU offload is deliberately unpinned: leaving --n-gpu-layers unset lets
# llama.cpp fit as many layers into free VRAM as the allocation budget allows,
# while an explicit count makes the load fail outright when it does not fit.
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

  # llama-swap spawns the child itself, so the key cannot be interpolated at
  # build time: systemd puts the agenix file in the credentials directory and
  # the child inherits that path from this script.
  llamaServer = pkgs.writeShellScript "llama-swap-llama-server" ''
    set -euo pipefail

    api_key="$(cat "''${CREDENTIALS_DIRECTORY}/api-key")"

    exec ${lib.getExe' llamaCpp "llama-server"} \
      --api-key "$api_key" \
      "$@"
  '';
in
{
  options.services.llama-server = {
    enable = lib.mkEnableOption "the llama.cpp model endpoint for local subagent dispatch";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8010;
      description = "TCP port llama-swap listens on (LAN clients address http://<host>:<port>/v1).";
    };

    contextSize = lib.mkOption {
      type = lib.types.int;
      default = 32768;
      description = "Context window per request (--ctx-size of the llama-server child).";
    };

    idleTimeout = lib.mkOption {
      type = lib.types.int;
      default = 1800;
      description = "Seconds a model stays loaded after its last request before llama-swap unloads it (llama-swap's per-model `ttl`).";
    };

    extraFlags = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra llama-server flags for the child, appended after the role's own.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.llama-swap = {
      enable = true;
      listenAddress = "0.0.0.0";
      inherit (cfg) port;
      settings = {
        # The first spawn downloads the GGUF before the child answers /health,
        # so the probe budget has to cover a ~17 GB pull on top of the load.
        healthCheckTimeout = 3600;
        models."qwen3.5-35b-a3b" = {
          ttl = cfg.idleTimeout;
          cmd = "${llamaServer} --port \${PORT} --alias qwen3.5-35b-a3b -hf unsloth/Qwen3.5-35B-A3B-GGUF:Q3_K_S -c ${toString cfg.contextSize} --parallel 1 --flash-attn on --cache-type-k q8_0 --cache-type-v q8_0 --jinja ${lib.escapeShellArgs cfg.extraFlags}";
        };
      };
    };

    systemd.services.llama-swap = {
      environment = {
        LLAMA_CACHE = dataDir;
      };
      serviceConfig = {
        # Holds the GGUF, so it has to outlive the child (and the unit).
        StateDirectory = "llama-server";
        LoadCredential = [ "api-key:${config.age.secrets.llama-server-key.path}" ];

        # GPU access: the device nodes have to stay visible to the loader and
        # the CUDA driver, which rules out the users namespace and the
        # write-xor-execute mapping check.
        PrivateDevices = false;
        PrivateUsers = lib.mkForce false;
        MemoryDenyWriteExecute = lib.mkForce false;
      };
    };

    networking.firewall.allowedTCPPorts = [ cfg.port ];
  };
}
