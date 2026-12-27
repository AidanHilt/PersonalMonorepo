{
  pkgs,
  # Extensions to run autoPatchelf on (see "Native binaries" above). Names are
  # package.json dependency names (e.g. "@ff-labs/pi-fff") or git repo names.
  autoPatchExtensions ? [ "@ff-labs/pi-fff" ],
}:

let
  inherit (pkgs) lib;

  # autoPatchelf rewrites ELF interpreters/RPATHs, so it only makes sense
  # (and only works: on Darwin its "dynamic linker" is /usr/lib/dyld, a
  # Mach-O file, which fails with "ELFError: Magic number does not match")
  # when building for Linux. On Darwin the npm install already selects
  # darwin prebuilds, so the whole patching step is skipped.
  isLinux = pkgs.stdenv.hostPlatform.isLinux;

  npmDepsHash = "sha256-mmSwZLvNOPuRzsrHvjFOilGS4q3x3WurN41pqEKjHKc=";

  nativeRuntimeLibs = [
    pkgs.stdenv.cc.cc.lib
  ];

  ignoreMissingNativeDeps = [
    "libc.musl-aarch64.so.1"
    "libc.musl-x86_64.so.1"
  ];

  # picrophone's `open`-launch diagnostics. The installPhase below writes this
  # file beside picrophone's mac.ts, which wires it to the `open` child, its
  # stderr and a connect timeout; the `picrophone-open-diagnostics` check runs
  # this exact text. No imports: mac.ts injects the clock and the sinks, so the
  # decision logic stays deterministic under `node --test`.
  picrophoneOpenDiagnostics = ''
    // Startup diagnostics for the `open` launch of Picrophone.app. `open`
    // detaches its child and exits at once, so a Launch Services refusal, a
    // spawn failure or an app that never dials back otherwise leaves voice mode
    // on "starting…" with no stated reason.

    /** How long Picrophone.app gets to connect back over the voice socket. */
    export const OPEN_CONNECT_TIMEOUT_MS = 30000;

    /** Bytes of `open`'s stderr kept for a warning; the tail carries the reason. */
    export const OPEN_STDERR_LIMIT = 2048;

    /** Longest stderr excerpt quoted in a notification. */
    const STDERR_EXCERPT_LIMIT = 400;

    /**
     * Keep the last `limit` characters written, plus a count of the dropped ones.
     * @param {number} [limit]
     */
    export function createStderrBuffer(limit = OPEN_STDERR_LIMIT) {
      let kept = "";
      let dropped = 0;
      return {
        /** @param {string} text */
        push(text) {
          if (!text) return;
          kept += text;
          const overflow = kept.length - limit;
          if (overflow > 0) {
            kept = kept.slice(overflow);
            dropped += overflow;
          }
        },
        /** One-line excerpt: whitespace collapsed, tail kept, bounded. */
        excerpt() {
          let flat = "";
          let space = false;
          for (const ch of kept) {
            if (ch.charCodeAt(0) <= 32) {
              space = flat.length > 0;
              continue;
            }
            if (space) {
              flat += " ";
              space = false;
            }
            flat += ch;
          }
          if (!flat) return "";
          const tail = flat.length > STDERR_EXCERPT_LIMIT ? flat.slice(-STDERR_EXCERPT_LIMIT) : flat;
          return dropped > 0 ? "…" + tail : tail;
        },
      };
    }

    /**
     * The message's `type` alone. Transcript and audio payloads stay out of the
     * log file.
     * @param {unknown} message
     */
    export function messageTypeName(message) {
      if (message && typeof message === "object" && "type" in message) {
        return String(message.type);
      }
      return "unknown";
    }

    /**
     * @typedef {object} OpenChildLike
     * @property {{ on(event: "data", listener: (chunk: unknown) => void): unknown } | null} [stderr]
     */

    /**
     * @typedef {object} OpenLaunchOptions
     * @property {number} [timeoutMs] Bound on waiting for the app to connect back.
     * @property {(message: { type: "warn", message: string }) => void} onMessage
     *   Sink for the single `warn` message a failed launch produces.
     * @property {() => void} [cleanup] Releases the socket and server a failed
     *   launch leaves behind.
     * @property {(message: string) => void} [log] Diagnostic trace sink.
     * @property {(run: () => void, ms: number) => unknown} [schedule] Clock override for tests.
     * @property {(handle: unknown) => void} [cancel] Clock override for tests.
     */

    /**
     * @typedef {object} OpenLaunch
     * @property {(child: OpenChildLike) => void} track Capture stderr and start the timeout.
     * @property {(error: unknown) => void} spawnFailed
     * @property {(code: number | null, signal: string | null) => void} exited
     * @property {(detail: string) => void} listenFailed
     * @property {() => void} connected
     * @property {() => void} stopped
     */

    /**
     * @param {OpenLaunchOptions} options
     * @returns {OpenLaunch}
     */
    export function createOpenLaunch(options) {
      const timeoutMs = options.timeoutMs ?? OPEN_CONNECT_TIMEOUT_MS;
      const schedule = options.schedule ?? ((run, ms) => setTimeout(run, ms));
      const cancel = options.cancel ?? ((handle) => clearTimeout(handle));
      const log = options.log ?? (() => {});
      const stderr = createStderrBuffer();

      /** @type {"starting" | "failed" | "connected" | "stopped"} */
      let phase = "starting";
      /** @type {unknown} */
      let timer = null;

      const stopTimer = () => {
        if (timer === null) return;
        cancel(timer);
        timer = null;
      };

      /** @param {string} reason */
      const fail = (reason) => {
        if (phase !== "starting") return;
        phase = "failed";
        stopTimer();
        const excerpt = stderr.excerpt();
        const message = "failed to launch Picrophone.app (" + reason + ")" + (excerpt ? ": " + excerpt : "");
        log(message);
        options.cleanup?.();
        options.onMessage({ type: "warn", message });
      };

      return {
        track(child) {
          if (phase !== "starting") return;
          child.stderr?.on("data", (chunk) => stderr.push(String(chunk)));
          timer = schedule(() => {
            timer = null;
            fail("nothing connected within " + duration(timeoutMs));
          }, timeoutMs);
        },
        spawnFailed(error) {
          fail("could not start the launch: " + describe(error));
        },
        exited(code, signal) {
          log("open exited code=" + code + " signal=" + signal);
          if (code === 0) return;
          fail(signal ? "open was killed by " + signal : "open exited with status " + code);
        },
        listenFailed(detail) {
          fail("could not create the voice socket: " + detail);
        },
        connected() {
          if (phase !== "starting") return;
          phase = "connected";
          stopTimer();
        },
        stopped() {
          phase = "stopped";
          stopTimer();
        },
      };
    }

    /** @param {number} ms */
    function duration(ms) {
      return ms % 1000 === 0 ? ms / 1000 + "s" : ms + "ms";
    }

    /** @param {unknown} error */
    function describe(error) {
      if (error && typeof error === "object" && "message" in error) {
        return String(error.message);
      }
      return String(error);
    }
  '';

  # picrophone's host-side launch request. The installPhase below writes this
  # file beside picrophone's mac.ts, which replaces its own `open` child with one
  # token-authenticated request to the voice launch helper the launcher started;
  # the `picrophone-voice-launch` check runs this exact text under `node --test`.
  # No template literals anywhere, so nothing here needs Nix escaping.
  picrophoneVoiceLaunch = ''
    // Host-side launch of Picrophone.app for picrophone's voice mode.
    //
    // The sandboxed process cannot start the app: nothing in the session may reach
    // LaunchServices. The launcher instead runs voice-launch-helper as the
    // invoking user, exports that helper's per-session socket and token into the
    // session, and the helper runs /usr/bin/open on the pinned Picrophone.app
    // bundle. There is deliberately no direct `open` fallback: without the helper
    // this module reports what to do instead.

    import { EventEmitter } from "node:events";
    import { connect as netConnect } from "node:net";

    /** Bound on the whole request/response exchange with the helper. */
    export const VOICE_LAUNCH_TIMEOUT_MS = 10000;

    /** Bound on the helper's answer, in characters. */
    export const VOICE_LAUNCH_RESPONSE_LIMIT = 4096;

    /** Environment variables the launcher exports into the session. */
    export const VOICE_LAUNCH_SOCKET_VAR = "PI_VOICE_LAUNCH_SOCKET";
    export const VOICE_LAUNCH_TOKEN_VAR = "PI_VOICE_LAUNCH_TOKEN";

    /** The one message a session without the host helper reports. */
    export const VOICE_LAUNCH_NOT_ENABLED =
      "voice input is not enabled for this session: relaunch it as `nix run .#start-agent -- --voice` (macOS, foreground only)";

    /**
     * @typedef {object} VoiceLaunchOptions
     * @property {Record<string, string | undefined>} [env] Environment source.
     * @property {string[]} [argv] Picrophone's own stt arguments, without the app.
     * @property {(message: string) => void} [log] Diagnostic trace sink.
     * @property {(path: string) => any} [connect] Transport override for tests.
     * @property {(run: () => void, ms: number) => unknown} [schedule] Clock override.
     * @property {(handle: unknown) => void} [cancel] Clock override.
     */

    /**
     * Ask the host helper to launch Picrophone.app.
     *
     * The returned emitter mirrors the child process mac.ts used to spawn: it
     * emits "close" with status 0 once the helper accepted the request -- the app
     * still has to connect back over the voice socket -- and "error" with a
     * bounded reason for everything else.
     *
     * @param {VoiceLaunchOptions} options
     */
    export function requestVoiceLaunch(options) {
      const emitter = new EventEmitter();
      const log = options.log || (() => {});
      const argv = Array.isArray(options.argv) ? options.argv.map(String) : [];
      const env = options.env || process.env;
      const schedule = options.schedule || ((run, ms) => setTimeout(run, ms));
      const cancel = options.cancel || ((handle) => clearTimeout(handle));
      const connect = options.connect || ((path) => netConnect({ path }));
      const socketPath = env[VOICE_LAUNCH_SOCKET_VAR] || "";
      const token = env[VOICE_LAUNCH_TOKEN_VAR] || "";

      if (!socketPath || !token) {
        log(VOICE_LAUNCH_NOT_ENABLED);
        schedule(() => emitter.emit("error", new Error(VOICE_LAUNCH_NOT_ENABLED)), 0);
        return emitter;
      }

      let settled = false;
      let timer = null;
      const settle = (error) => {
        if (settled) return;
        settled = true;
        if (timer !== null) {
          cancel(timer);
          timer = null;
        }
        if (error) {
          log("voice launch request failed: " + error.message);
          emitter.emit("error", error);
          return;
        }
        log("voice launch request accepted");
        emitter.emit("close", 0, null);
      };

      timer = schedule(
        () => settle(new Error("the voice launch helper did not answer within " + duration(VOICE_LAUNCH_TIMEOUT_MS))),
        VOICE_LAUNCH_TIMEOUT_MS,
      );

      let socket;
      try {
        socket = connect(socketPath);
      } catch (error) {
        if (timer !== null) {
          cancel(timer);
          timer = null;
        }
        schedule(() => settle(new Error("could not reach the voice launch helper: " + describe(error))), 0);
        return emitter;
      }

      let answer = "";
      const finish = (error) => {
        try {
          socket.destroy();
        } catch {}
        settle(error);
      };

      socket.setEncoding("utf8");
      socket.on("connect", () => {
        socket.write(JSON.stringify({ token, argv }) + "\n");
      });
      socket.on("data", (chunk) => {
        answer += String(chunk);
        if (answer.length > VOICE_LAUNCH_RESPONSE_LIMIT) {
          finish(new Error("the voice launch helper's answer was larger than " + VOICE_LAUNCH_RESPONSE_LIMIT + " bytes"));
          return;
        }
        const newline = answer.indexOf("\n");
        if (newline < 0) return;
        let parsed;
        try {
          parsed = JSON.parse(answer.slice(0, newline));
        } catch {
          finish(new Error("the voice launch helper's answer is not JSON"));
          return;
        }
        if (parsed && parsed.ok === true) {
          finish(null);
          return;
        }
        const reason = String((parsed && parsed.error) || "no reason given").slice(0, 200);
        finish(new Error("the voice launch helper refused the launch: " + reason));
      });
      socket.on("error", (error) => {
        settle(new Error("could not reach the voice launch helper: " + describe(error)));
      });
      socket.on("close", () => {
        settle(new Error("the voice launch helper closed the connection without answering"));
      });
      return emitter;
    }

    /** @param {number} ms */
    function duration(ms) {
      return ms % 1000 === 0 ? ms / 1000 + "s" : ms + "ms";
    }

    /** @param {unknown} error */
    function describe(error) {
      if (error && typeof error === "object" && "message" in error) {
        return String(error.message);
      }
      return String(error);
    }
  '';

  npmExtensions = pkgs.buildNpmPackage {
    pname = "pi-extra-extensions-node-modules";
    version = "0.0.0";
    src = ./extensions;
    inherit npmDepsHash;
    nodejs = pkgs.nodejs_24;

    dontNpmBuild = true;

    npmDepsFetcherVersion = 2;

    npmFlags = [
      "--omit=peer"
      "--omit=dev"
      "--libc=glibc"
    ];

    # Copy the npm cache into a writable location at build time. Doesn't
    # affect npmDepsHash; it just lets npm write its own logs (otherwise an
    # error gets buried under a secondary "can't write to _logs" message),
    # and avoids read-only-cache failures.
    makeCacheWritable = true;

    installPhase = ''
      runHook preInstall
      mkdir -p "$out"
      cp -r node_modules "$out/node_modules"

      # ---- Source patches -------------------------------------------------
      # Applied to the RESOLVED package, after the copy above: entirely
      # post-cache, so npmDepsHash and package-lock.json are untouched (only a
      # dependency change moves them). Each patch is followed by a grep
      # assertion on the patched text, so an extension version bump that
      # changes the source fails this build rather than silently no-op-ing.

      # @gotgenes/pi-subagents-worktrees: cleanupWorktree() commits a subagent
      # worktree with `git add -A`, which respects .gitignore. This repo
      # gitignores .agent/ (agent-validate's bookkeeping), so the validation
      # artifact .agent/validated.json never made it into the branch commit --
      # and agent-stage reads that artifact FROM the branch, so its own checks
      # could never pass. Force-add it directly after stageAll(), before the
      # commit. runGit throws on a non-zero git exit, hence the try/catch:
      # absent is fine (a no-changes worktree is removed without committing).
      # The needle appears exactly once at v0.3.3 -- commitStaged's hook-retry
      # path uses stageAll(worktreePath), a different parameter name.
      #
      # NOTE: the insertion below sits 2 spaces deeper than the file it lands
      # in. Nix strips this phase's own indentation from every line, so the
      # source's 10/12 spaces become the 4-space `try` / 6-space body the
      # surrounding TypeScript uses. Keep that offset when editing it.
      worktreeTs="$out/node_modules/@gotgenes/pi-subagents-worktrees/src/worktree.ts"
      substituteInPlace "$worktreeTs" \
        --replace 'stageAll(worktree.path);' 'stageAll(worktree.path);
          try {
            // stageAll respects .gitignore, and repos commonly gitignore .agent/
            // (agent-validate bookkeeping). agent-stage reads the validation
            // artifact from the branch commit, not the (now-removed) worktree, so
            // the artifact must ride along in the commit: force-add it.
            runGit(worktree.path, ["add", "-f", "--", ".agent/validated.json"]);
          } catch (err) {
            debugLog("force-add .agent/validated.json (absent is fine)", err);
          }'

      # Fail loudly if the patch above stopped applying (substituteInPlace is
      # a no-op when its needle is gone).
      grep -Fq '"add", "-f", "--", ".agent/validated.json"' "$worktreeTs" || {
        echo "ERROR: extra-extensions.nix: the @gotgenes/pi-subagents-worktrees patch did not apply." >&2
        echo "       The extension source changed (version bump?); re-verify the substituteInPlace needle/replacement." >&2
        exit 1
      }

      # ---- picrophone: startup diagnostics for the `open` launch -----------
      # `open` detaches Picrophone.app and exits at once, so a Launch Services
      # refusal, a spawn failure or an app that never dials back left voice mode
      # on "starting…" with no reason. The module comes from
      # picrophoneOpenDiagnostics above (run by the `picrophone-open-diagnostics`
      # check); mac.ts only gets the one-line wiring edits below.
      macDir="$out/node_modules/picrophone/extension/voice/native"
      macTs="$macDir/mac.ts"
      cp ${pkgs.writeText "open-diagnostics.mjs" picrophoneOpenDiagnostics} "$macDir/open-diagnostics.mjs"

      # Nix indented strings keep backslashes verbatim, so the needles and
      # replacements below use $'...' (bash ANSI-C quoting) for their escapes.
      substituteInPlace "$macTs" \
        --replace $'from "../protocol";' \
          $'from "../protocol";\nimport { createOpenLaunch, messageTypeName, OPEN_CONNECT_TIMEOUT_MS } from "./open-diagnostics.mjs";'

      substituteInPlace "$macTs" \
        --replace $'\t\tconn = socket;' \
          $'\t\tconn = socket;\n\t\tlaunch.connected();'

      substituteInPlace "$macTs" \
        --replace $'\t\t\t\tlog(`recv: ''${JSON.stringify(obj)}`);' \
          $'\t\t\t\tlog(`recv type=''${messageTypeName(obj)}`);'

      substituteInPlace "$macTs" \
        --replace $'\t\t\t\tif (raw.length && raw[0] !== "{") log(`recv (unparsed): ''${raw}`);' \
          $'\t\t\t\tif (raw.length && raw[0] !== "{") log(`recv (unparsed) ''${raw.length} bytes`);'

      # The wiring sits after cleanup(), which its failure path calls.
      substituteInPlace "$macTs" \
        --replace $'\tserver.on("error", (e) => log(`socket server error: ''${String(e)}`));' \
          $'\tconst launch = createOpenLaunch({ timeoutMs: OPEN_CONNECT_TIMEOUT_MS, log, onMessage, cleanup });\n\n\tserver.on("error", (e) => launch.listenFailed(`socket server error: ''${String(e)}`));'

      substituteInPlace "$macTs" \
        --replace $'\t\tconst child: ChildProcess = spawn("open", args, { stdio: "ignore" });' \
          $'\t\tconst child: ChildProcess = spawn("open", args, { stdio: ["ignore", "ignore", "pipe"] });\n\t\tlaunch.track(child);'
      substituteInPlace "$macTs" \
        --replace $'\t\t\tonMessage({ type: "warn", message: "failed to launch Picrophone.app" });' \
          $'\t\t\tlaunch.spawnFailed(e);'

      # `close`, not `exit`: stderr must be drained before its tail is quoted.
      substituteInPlace "$macTs" \
        --replace $'\t\tchild.on("exit", (code) => log(`open exited code=''${code}`));' \
          $'\t\tchild.on("close", (code, signal) => launch.exited(code, signal));'

      substituteInPlace "$macTs" \
        --replace $'\t\t\tstopped = true;' \
          $'\t\t\tstopped = true;\n\t\t\tlaunch.stopped();'

      # Fail loudly on any drift, above all a version bump that rewrote mac.ts.
      for needle in \
        'from "./open-diagnostics.mjs"' \
        'launch.track(child);' \
        'launch.connected();' \
        'launch.stopped();' \
        'launch.spawnFailed(e);' \
        'launch.listenFailed(' \
        'launch.exited(code, signal)' \
        'messageTypeName(obj)' \
        'OPEN_CONNECT_TIMEOUT_MS, log, onMessage, cleanup'
      do
        grep -Fq "$needle" "$macTs" || {
          echo "ERROR: extra-extensions.nix: the picrophone open-diagnostics patch did not apply ('$needle' absent)." >&2
          echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new mac.ts." >&2
          exit 1
        }
      done

      # Transcripts and audio stay out of the log file.
      ! grep -Fq 'JSON.stringify(obj)' "$macTs" || {
        echo "ERROR: extra-extensions.nix: mac.ts still logs whole STT messages (transcripts)." >&2
        exit 1
      }

      # ---- picrophone: launch Picrophone.app through the host helper ------
      # The sandbox may not reach LaunchServices at all, so the `open` child is
      # replaced by one token-authenticated request to the voice launch helper
      # the launcher started (see picrophoneVoiceLaunch above, and the
      # `picrophone-voice-launch` check). There is no direct-open fallback.
      cp ${pkgs.writeText "voice-launch.mjs" picrophoneVoiceLaunch} "$macDir/voice-launch.mjs"

      substituteInPlace "$macTs" \
        --replace $'import { createOpenLaunch, messageTypeName, OPEN_CONNECT_TIMEOUT_MS } from "./open-diagnostics.mjs";' \
          $'import { createOpenLaunch, messageTypeName, OPEN_CONNECT_TIMEOUT_MS } from "./open-diagnostics.mjs";\nimport { requestVoiceLaunch } from "./voice-launch.mjs";'

      substituteInPlace "$macTs" \
        --replace $'\t\tlog(`listening on ''${sockPath}; launching: open ''${args.join(" ")}`);' \
          $'\t\tlog(`listening on ''${sockPath}; requesting a launch through the voice helper`);'

      # args[0..2] are `-n <app> --args`: the executable and the app bundle are
      # the helper's to choose, so only picrophone's own stt arguments travel.
      substituteInPlace "$macTs" \
        --replace $'\t\tconst child: ChildProcess = spawn("open", args, { stdio: ["ignore", "ignore", "pipe"] });' \
          $'\t\tconst child: ChildProcess = requestVoiceLaunch({ argv: args.slice(3), log });'

      for needle in \
        'from "./voice-launch.mjs"' \
        'requestVoiceLaunch({ argv: args.slice(3), log })' \
        'requesting a launch through the voice helper'
      do
        grep -Fq "$needle" "$macTs" || {
          echo "ERROR: extra-extensions.nix: the picrophone voice-launch patch did not apply ('$needle' absent)." >&2
          echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new mac.ts." >&2
          exit 1
        }
      done

      # The sandbox must never hand an app to LaunchServices itself.
      ! grep -Fq 'spawn("open"' "$macTs" || {
        echo 'ERROR: extra-extensions.nix: mac.ts still spawns open directly (the launch belongs to the host helper).' >&2
        exit 1
      }

      runHook postInstall
    '';

    postFixup = ''
      grep -rIlZ "${pkgs.nodejs_24}" "$out" \
        | xargs -0 -r sed -i "s|${pkgs.nodejs_24}|${pkgs.nodejs-slim_24}|g"
    '';

    # Fail the build (naming the offending file) if any reference to the full
    # nodejs survives, so this can't silently regress after a lockfile bump.
    disallowedReferences = [ pkgs.nodejs_24 ];

  };

  # Parsed manifest -- the single source of truth for which packages are
  # extensions (as opposed to the flattened transitive dependency tree and
  # npm's own bookkeeping that also live under node_modules/).
  npmPackageJson = builtins.fromJSON (builtins.readFile ./extensions/package.json);

  npmExtensionNames = builtins.attrNames (npmPackageJson.dependencies or { });

  npmExtensionDirName = name: lib.last (lib.splitString "/" name);

  # Extensions declared on every platform (one lockfile, one npmDepsHash) but
  # not surfaced flat on Linux, where pi would discover a command that cannot
  # work. picrophone drives a macOS .app and has no Linux implementation.
  linuxOmittedExtensions = [ "picrophone" ];

  unknownOmittedExtensions = lib.filter (
    n: !(builtins.elem n npmExtensionNames)
  ) linuxOmittedExtensions;

  flatExtensionNames =
    assert lib.assertMsg (unknownOmittedExtensions == [ ])
      "extra-extensions.nix: linuxOmittedExtensions names unknown extension(s): ${lib.concatStringsSep ", " unknownOmittedExtensions}";
    if isLinux then lib.subtractLists linuxOmittedExtensions npmExtensionNames else npmExtensionNames;

  # Dependency trees the .d.ts/.map trim must leave alone. Deleting a file from
  # a code-signed .app invalidates the signature, and macOS ties TCC grants to
  # it. picrophone-darwin ships Picrophone.app.
  trimImmuneDirs = [ "picrophone-darwin" ];

  pruneTrimImmune = lib.concatMapStringsSep " " (
    n: ''-path "$out/node_modules/${n}" -prune -o''
  ) trimImmuneDirs;

  # The npm specs a user needs to merge into their own settings.json
  # `packages` array as "npm:<spec>" entries. Derived straight from
  # package.json's dependencies (name@version), since that's what a user
  # edits day to day.
  npmExtensionSpecs = lib.mapAttrsToList (name: version: "${name}@${version}") (
    npmPackageJson.dependencies or { }
  );

  # ---- git-sourced extensions ---------------------------------------------
  gitExtensions = import ./extensions/git-extensions.nix;

  # Parses "git:github.com/owner/repo@rev" -> { owner, repo, rev }.
  parseGitSpec =
    spec:
    let
      rest = lib.removePrefix "git:github.com/" spec;
      parts = lib.splitString "/" rest;
      owner = builtins.elemAt parts 0;
      repoRev = lib.splitString "@" (builtins.elemAt parts 1);
    in
    {
      inherit owner;
      repo = builtins.elemAt repoRev 0;
      rev = builtins.elemAt repoRev 1;
    };

  fetchGitExt =
    spec: hash:
    let
      parsed = parseGitSpec spec;
    in
    pkgs.fetchFromGitHub {
      inherit (parsed) owner repo rev;
      inherit hash;
    };

  gitExtFetched = builtins.mapAttrs fetchGitExt gitExtensions;

  # Directory name for each git-sourced extension: the `repo` portion of
  # the spec, NOT the full spec string (which contains `/` and `:` and
  # can't be used as a single path component).
  gitExtensionDirName = spec: (parseGitSpec spec).repo;

  # ---- opt-in native patching ---------------------------------------------
  # Every requested name must be a known extension, so a typo fails at eval time
  # instead of silently patching nothing.
  knownExtensionNames =
    npmExtensionNames ++ map gitExtensionDirName (builtins.attrNames gitExtensions);
  unknownPatchTargets = lib.filter (n: !(builtins.elem n knownExtensionNames)) autoPatchExtensions;
  patchTargets =
    assert lib.assertMsg (unknownPatchTargets == [ ])
      "extra-extensions.nix: autoPatchExtensions names unknown extension(s): ${lib.concatStringsSep ", " unknownPatchTargets}";
    autoPatchExtensions;

  # Flattened output dir for each target (scope stripped; same rule as above).
  patchTargetDirs = map npmExtensionDirName patchTargets;

  # `find` prune clauses that skip every declared extension's own directory
  # inside the shared node_modules, so cruft trimming only touches third-party
  # dependencies. Extensions may legitimately ship .d.ts/.map/etc. that they
  # (or pi) load, and we can't know in advance which.
  pruneDeclaredExtensions = lib.concatMapStringsSep " " (
    n: ''-path "$out/node_modules/${n}" -prune -o''
  ) npmExtensionNames;

  extraExtensions =
    pkgs.runCommand "pi-extra-extensions"
      {
        nativeBuildInputs = [
          pkgs.jq
        ]
        ++ lib.optionals isLinux [ pkgs.autoPatchelfHook ];

        # Where autoPatchelf looks for the sonames the binaries ask for.
        buildInputs = lib.optionals isLinux nativeRuntimeLibs;

        # See ignoreMissingNativeDeps above. Passed through to the hook's
        # environment; a list of sonames/patterns on current nixpkgs.
        autoPatchelfIgnoreMissingDeps = ignoreMissingNativeDeps;

        # Guard against the full nodejs (npm + corepack) re-entering the image
        # closure via any copied file. npmExtensions already enforces this for
        # node_modules; this also covers the git-extension sources and anything
        # else added to this output later.
        disallowedReferences = [ pkgs.nodejs_24 ];
      }
      ''
        mkdir -p "$out"

        # The full hoisted node_modules tree, shared by every extension. npm
        # hoists each package's dependencies to the top of node_modules rather
        # than nesting them inside the package, so copying an extension's own
        # directory alone (below) leaves its deps behind. Shipping the whole
        # tree at $out/node_modules means that once a consumer copies $out/. into
        # ~/.pi/agent/extensions/, Node resolves each extension's require(...) by
        # walking up from extensions/<name>/ to extensions/node_modules/. (An
        # extension that bundles its own node_modules/ still wins locally, so
        # this is purely additive and doesn't disturb other extensions copied
        # into the same directory.)
        cp -RL "${npmExtensions}/node_modules" "$out/node_modules"

        # Prebuilt native binaries always ship both -gnu and -musl variants for
        # a given platform (e.g. @ast-grep/napi-linux-x64-musl,
        # @ff-labs/fff-bin-linux-arm64-musl, @yuuang/ffi-rs-linux-x64-musl); the
        # image is glibc-based, so the musl copies never load and are pure
        # dead weight. Strip the whole naming convention (node_modules/@*/*-musl)
        # rather than an explicit list, so any future musl variant pulled in by
        # a lockfile bump is caught too. (--libc=glibc in npmFlags should already
        # have prevented these; this is the fallback.) ignoreMissingNativeDeps
        # above is kept regardless, in case anything still probes for the removed
        # sonames.
        chmod -R u+w "$out/node_modules"
        shopt -s nullglob
        for d in "$out"/node_modules/@*/*-musl; do
          rm -rf -- "$d"
        done
        shopt -u nullglob

        # Drop source maps, type declarations and tsbuildinfo from third-party
        # dependencies (never loaded at runtime). Declared extensions' own
        # directories (see pruneDeclaredExtensions) and signed app bundles
        # (see pruneTrimImmune) are skipped. Deliberately NOT
        # removing *.md (pi packages ship skills/prompt templates as markdown) or
        # *.ts (pi loads extension TypeScript directly). -exec rather than
        # -delete, because -delete implies -depth and breaks -prune. Done before
        # the flat per-extension copies below, so they inherit the trim.
        find "$out/node_modules" \
          ${pruneDeclaredExtensions} \
          ${pruneTrimImmune} \
          -type f \( -name '*.map' -o -name '*.d.ts' -o -name '*.d.mts' \
                     -o -name '*.d.cts' -o -name '*.tsbuildinfo' \) \
          -exec rm -f {} +

        # Each declared npm extension, surfaced flat at $out/<dir>/ where pi
        # discovers extensions -- <dir> is the package basename with any npm
        # scope stripped (see npmExtensionDirName), matching the flat layout the
        # git extensions already load under. The full scoped package still lives
        # inside the shared $out/node_modules/ for dependency resolution. On
        # Linux only the platform-gated subset in flatExtensionNames is laid
        # down; a skipped package stays resolvable in node_modules.
        ${lib.concatStringsSep "\n" (
          map (
            name:
            let
              dir = npmExtensionDirName name;
            in
            ''
              mkdir -p "$out/${dir}"
              cp -RL "${npmExtensions}/node_modules/${name}/." "$out/${dir}/"
            ''
          ) flatExtensionNames
        )}

        # Git-sourced extensions: source only. A git checkout ships no
        # node_modules, so a git extension's own npm dependencies are installed
        # ONLY if they're also declared in extensions/package.json (so they land
        # in the shared node_modules above). Otherwise it will fail at load time
        # with "Cannot find module '<dep>'".
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            spec: drv:
            let
              name = gitExtensionDirName spec;
            in
            ''
              mkdir -p "$out/${name}"
              cp -RL "${drv}/." "$out/${name}/"
            ''
          ) gitExtFetched
        )}

        # Make prebuilt native binaries loadable on Nix -- only for the extensions
        # named in autoPatchExtensions. For each: patch its flattened dir, then
        # walk package.json dependencies + optionalDependencies through the shared
        # node_modules (hoisted native addons live there, not in the extension's
        # own dir) and patch every package reached. Packages that aren't installed
        # (other-arch/OS optional deps) are skipped. `cp -RL` leaves the store
        # copies read-only, so chmod just the selected dirs before patchelf runs.
        # An unsatisfied library fails the build loudly; see nativeRuntimeLibs.
        ${lib.optionalString isLinux ''
          patchDirs=()
          seenPkgs=" "
          walkDeps() {
            local pkg="$1" pj dep
            case "$seenPkgs" in *" $pkg "*) return 0;; esac
            seenPkgs="$seenPkgs$pkg "
            pj="$out/node_modules/$pkg/package.json"
            [ -f "$pj" ] || return 0
            patchDirs+=("$out/node_modules/$pkg")
            for dep in $(jq -r '((.dependencies // {}) + (.optionalDependencies // {})) | keys[]' "$pj"); do
              walkDeps "$dep"
            done
          }
          ${lib.concatStringsSep "\n" (
            lib.zipListsWith (name: dir: ''
              patchDirs+=("$out/${dir}")
              walkDeps "${name}"
            '') patchTargets patchTargetDirs
          )}

          if [ "''${#patchDirs[@]}" -gt 0 ]; then
            chmod -R u+w "''${patchDirs[@]}"

            # Strip prebuilt ELF binaries/addons (they usually ship unstripped,
            # often tens of MB of symbols). Must happen BEFORE autoPatchelf so
            # patchelf's edits are not undone. runCommand has no fixup phase, so
            # nothing strips for us. Only real ELF files are touched (magic-byte
            # check), so scripts and data files are left alone.
            elfmagic="$(printf '\177ELF')"
            while IFS= read -r -d "" f; do
              if [ "$(head -c4 "$f" 2>/dev/null)" = "$elfmagic" ]; then
                strip --strip-unneeded "$f" 2>/dev/null || true
              fi
            done < <(find "''${patchDirs[@]}" -type f \
                       \( -name '*.node' -o -name '*.so' -o -name '*.so.*' -o -perm -u+x \) \
                       -print0)

            autoPatchelf "''${patchDirs[@]}"
          fi
        ''}
      '';

  packagesListFragment =
    map (spec: "npm:${spec}") npmExtensionSpecs ++ builtins.attrNames gitExtensions;

in
extraExtensions
// {
  inherit
    packagesListFragment
    linuxOmittedExtensions
    trimImmuneDirs
    picrophoneOpenDiagnostics
    picrophoneVoiceLaunch
    ;
}
