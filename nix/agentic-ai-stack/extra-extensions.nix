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

  # picrophone's `picrophone tts` playback diagnostics. speak() pipes the text to
  # the synth on stdin and treated exit, close and error alike as success while
  # ignoring stderr, so a silent engine failure read as a reply that played. The
  # installPhase below writes this file beside picrophone's mac.ts, which wires it
  # to the tts child; the `picrophone-tts-diagnostics` check runs this exact text.
  # No imports and no template literals: mac.ts injects the sinks, so the decision
  # logic stays deterministic under `node --test`.
  picrophoneTtsDiagnostics = ''
    // Playback diagnostics for the `picrophone tts` child. The spoken text travels
    // on stdin, so the exit status, a signal and a bounded stderr tail are the only
    // evidence a synth produced no audio. The text itself is neither logged nor
    // persisted: whatever stderr echoes back is scrubbed against it before it is
    // buffered.

    /** Bytes of stderr kept for a warning; the tail carries the reason. */
    export const TTS_STDERR_LIMIT = 2048;

    /** Longest stderr excerpt quoted in a notification. */
    const STDERR_EXCERPT_LIMIT = 400;

    /** Shortest needle scrubbed out of stderr; anything shorter is a common word. */
    const REDACT_MIN_LENGTH = 3;

    /** Stand-in for anything stderr echoed from the spoken text. */
    export const REDACTED_TEXT = "[spoken text]";

    /**
     * Keep the last `limit` characters written, plus a count of the dropped ones.
     * @param {number} [limit]
     */
    export function createStderrBuffer(limit = TTS_STDERR_LIMIT) {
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
     * Scrubber for one utterance: the text, its whitespace-collapsed form and each
     * of its lines are replaced wherever stderr echoes them, longest first.
     * @param {string} text
     */
    export function redactSpokenText(text) {
      const raw = typeof text === "string" ? text : "";
      const candidates = [raw.trim(), raw.replace(/\s+/g, " ").trim()];
      for (const line of raw.split("\n")) candidates.push(line.trim());
      /** @type {Set<string>} */
      const needles = new Set();
      for (const candidate of candidates) {
        if (candidate.length >= REDACT_MIN_LENGTH) needles.add(candidate);
      }
      const ordered = [...needles].sort((a, b) => b.length - a.length);
      return (input) => {
        let out = String(input);
        for (const needle of ordered) {
          if (out.includes(needle)) out = out.split(needle).join(REDACTED_TEXT);
        }
        return out;
      };
    }

    /**
     * @typedef {object} TtsChildLike
     * @property {{ on(event: "data", listener: (chunk: unknown) => void): unknown } | null} [stderr]
     */

    /**
     * @typedef {object} TtsRunOptions
     * @property {(message: string) => void} [warn] Sink for the single warning a
     *   failed playback produces.
     * @property {number} [timeoutMs] The bound speak() kills the child at.
     * @property {string} [engine] Engine hint handed to `picrophone tts`.
     * @property {(text: string) => string} [redact] Scrubber applied to stderr.
     * @property {(message: string) => void} [log] Diagnostic trace sink.
     */

    /**
     * @typedef {object} TtsRun
     * @property {(child: TtsChildLike) => void} track Capture the child's stderr.
     * @property {(error: unknown) => void} spawnFailed
     * @property {(code: number | null, signal: string | null) => void} exited
     * @property {() => void} timedOut
     * @property {() => void} stopped
     */

    /**
     * @param {TtsRunOptions} [options]
     * @returns {TtsRun}
     */
    export function createTtsRun(options = {}) {
      const warn = options.warn ?? (() => {});
      const log = options.log ?? (() => {});
      const redact = options.redact ?? ((text) => text);
      const engine = options.engine ? String(options.engine) : "auto";
      const timeoutMs = options.timeoutMs ?? 15000;
      const stderr = createStderrBuffer();

      /** @type {"playing" | "settled" | "stopped"} */
      let phase = "playing";

      /**
       * Report the one failure this playback produces, at most once.
       * @param {string} reason
       */
      const fail = (reason) => {
        if (phase !== "playing") return;
        phase = "settled";
        const excerpt = stderr.excerpt();
        const message = "picrophone tts (" + engine + ") " + reason + (excerpt ? ": " + excerpt : "");
        log(message);
        try {
          warn(message);
        } catch {}
      };

      return {
        track(child) {
          if (phase !== "playing") return;
          child.stderr?.on("data", (chunk) => stderr.push(redact(String(chunk))));
        },
        spawnFailed(error) {
          fail("could not start: " + describe(error));
        },
        exited(code, signal) {
          log("picrophone tts exited code=" + code + " signal=" + signal);
          if (phase !== "playing") return;
          if (code === 0 && !signal) {
            phase = "settled";
            return;
          }
          if (signal) {
            fail("was killed by " + signal);
          } else if (code === null || code === undefined) {
            fail("exited without a status");
          } else {
            fail("exited with status " + code);
          }
        },
        timedOut() {
          fail("produced no completion within " + duration(timeoutMs));
        },
        stopped() {
          if (phase === "playing") phase = "stopped";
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

  # picrophone's wake phrases. Each spoken utterance has to carry one of them
  # before it reaches the agent; the words after it are the utterance. The
  # installPhase below writes this file beside mac.ts, and the
  # `picrophone-wake-phrases` check runs this exact text under `node --test`.
  #
  # Nothing here knows about pi, the socket or the audio: it is the decision
  # logic alone, which is what makes it testable without a process.
  # No template literals or `${` anywhere, so nothing here needs Nix escaping.
  picrophoneWakePhrases = ''
    // Wake-phrase detection for spoken utterances.
    //
    // Two match modes exist because the mic also hears our own speech while a
    // reply plays: a fresh utterance has to OPEN with the phrase, while a
    // transcript captured during playback may carry it anywhere (the echo
    // garbles whatever precedes it). Whatever the speaker said after the phrase
    // is the utterance, word for word.

    /** Longest wake phrase, in characters. */
    export const WAKE_PHRASE_MAX_CHARS = 40;

    /** Most wake phrases one session may listen for. */
    export const MAX_WAKE_PHRASES = 4;

    /** The wake phrase a session listens for until one is configured. */
    export const DEFAULT_WAKE_PHRASES = ["jarvis"];

    /** The two match modes: a fresh utterance, or a garbled one. */
    export const WAKE_MODES = ["start", "anywhere"];

    /**
     * Normalize one wake phrase: lowercase, single spaces, no surrounding
     * punctuation. Anything that is not a usable phrase normalizes to "".
     * @param {unknown} value
     * @returns {string}
     */
    export function normalizeWakePhrase(value) {
      if (typeof value !== "string") return "";
      return value
        .toLowerCase()
        .replace(/[\s\u00a0]+/g, " ")
        .replace(/^[\s.,;:!?'-]+/, "")
        .replace(/[\s.,;:!?'-]+$/, "")
        .trim();
    }

    /**
     * Resolve a configured phrase list into what a session listens for:
     * normalized, de-duplicated, bounded, and never empty.
     * @param {unknown} value
     * @returns {string[]}
     */
    export function resolveWakePhrases(value) {
      const raw = Array.isArray(value) ? value : [];
      const phrases = [];
      for (const entry of raw) {
        const phrase = normalizeWakePhrase(entry);
        if (!phrase || phrase.length > WAKE_PHRASE_MAX_CHARS) continue;
        if (phrases.includes(phrase)) continue;
        phrases.push(phrase);
        if (phrases.length === MAX_WAKE_PHRASES) break;
      }
      return phrases.length ? phrases : DEFAULT_WAKE_PHRASES.slice();
    }

    /**
     * Parse one `/wake` argument into the phrases the session should listen
     * for, separated by commas or semicolons.
     * @param {unknown} value
     * @returns {{ ok: true, phrases: string[] } | { ok: false, error: string }}
     */
    export function parseWakeArgument(value) {
      const text = typeof value === "string" ? value : "";
      const phrases = [];
      for (const part of text.split(/[,;]+/)) {
        const phrase = normalizeWakePhrase(part);
        if (!phrase) {
          return { ok: false, error: "a wake phrase may not be blank" };
        }
        if (phrase.length > WAKE_PHRASE_MAX_CHARS) {
          return {
            ok: false,
            error: "a wake phrase is at most " + WAKE_PHRASE_MAX_CHARS + " characters",
          };
        }
        if (!phrases.includes(phrase)) phrases.push(phrase);
      }
      if (!phrases.length || phrases.length > MAX_WAKE_PHRASES) {
        return { ok: false, error: "a session listens for at most " + MAX_WAKE_PHRASES + " wake phrases" };
      }
      return { ok: true, phrases };
    }

    /**
     * @typedef {object} WakeMatch
     * @property {boolean} heard Whether one of the phrases occurred.
     * @property {string} phrase The phrase that matched, normalized; "" if none.
     * @property {string} rest Everything said after it, in the speaker's words.
     */

    /**
     * @param {unknown} text A transcript, partial or final.
     * @param {string[]} phrases The session's wake phrases.
     * @param {"start" | "anywhere"} [mode]
     * @returns {WakeMatch}
     */
    export function detectWake(text, phrases, mode = "start") {
      const spoken = typeof text === "string" ? text : "";
      const list = Array.isArray(phrases) ? phrases : [];
      let best = null;
      for (const phrase of list) {
        const pattern = phrasePattern(phrase, mode === "anywhere" ? "anywhere" : "start");
        if (!pattern) continue;
        const match = pattern.exec(spoken);
        if (!match) continue;
        if (!best || match.index < best.index) {
          best = { index: match.index, end: match.index + match[0].length, phrase: normalizeWakePhrase(phrase) };
        }
      }
      if (!best) return { heard: false, phrase: "", rest: "" };
      const rest = spoken
        .slice(best.end)
        .replace(/^[\s.,;:!?'-]+/, "")
        .trim();
      return { heard: true, phrase: best.phrase, rest };
    }

    /**
     * One phrase as a matcher. Words may be separated by any whitespace, which
     * is what a transcript's own spacing looks like, and the phrase has to end
     * on a word boundary so `jarvis` never matches inside `jarvisonic`.
     * @param {unknown} phrase
     * @param {"start" | "anywhere"} mode
     * @returns {RegExp | null}
     */
    function phrasePattern(phrase, mode) {
      const words = normalizeWakePhrase(phrase).split(" ").filter(Boolean);
      if (!words.length) return null;
      // Escape everything a phrase could mean to a regex; the character class
      // is spelled so that no interpolation opener appears in this file.
      const escaped = words.map((word) => word.replace(/[.*+?^$()|[\]{}\\]/g, "\\$&"));
      const body = escaped.join("[\\s,]+");
      const end = "(?![\\p{L}\\p{N}])";
      return mode === "anywhere"
        ? new RegExp("(?:^|[^\\p{L}\\p{N}]+)" + body + end, "iu")
        : new RegExp("^\\s*" + body + end, "iu");
    }
  '';

  # picrophone's one spoken acknowledgment per thinking turn. Upstream looped a
  # hum for the whole wait; a single short word does the same job without an
  # endless sound. The installPhase below writes this file beside mac.ts, and
  # the `picrophone-ack-timer` check runs this exact text under `node --test`.
  #
  # The phrase itself is spoken by the caller through the same queue as the
  # reply, which is what keeps two sounds from overlapping; this module owns only
  # the race between the timer and the reply.
  # No template literals or `${` anywhere, so nothing here needs Nix escaping.
  picrophoneAckTimer = ''
    // One spoken acknowledgment per thinking turn.
    //
    // The timer starts with the turn and fires only if nothing has started
    // speaking by then. A reply that speaks first, a turn that ends, an
    // interruption and leaving voice mode all cancel it, and a fired
    // acknowledgment can never fire twice.

    /** How long a turn may stay silent before it is acknowledged, in ms. */
    export const ACK_DELAY_MS = 2000;

    /** The preprogrammed acknowledgments, one picked at random per turn. */
    export const ACK_PHRASES = ["Right away sir", "On it.", "Are you sure that's a good idea?", "Engaging thrusters", "One moment please", "Processing request"];

    /**
     * @typedef {object} AcknowledgmentOptions
     * @property {string[]} [phrases] The preprogrammed acknowledgments.
     * @property {number} [delayMs] How long the turn may stay silent.
     * @property {() => number} [random] Randomness for the pick.
     * @property {(phrase: string) => void} [acknowledge] Speaks the picked one.
     * @property {(message: string) => void} [log] Diagnostic trace sink.
     * @property {(run: () => void, ms: number) => unknown} [schedule] Clock override.
     * @property {(timer: unknown) => void} [clear] Clock override.
     */

    /**
     * @param {AcknowledgmentOptions} [options]
     */
    export function createAcknowledgment(options = {}) {
      const phrases = Array.isArray(options.phrases)
        ? options.phrases.filter((phrase) => typeof phrase === "string" && phrase.trim())
        : ACK_PHRASES;
      const delayMs = Number.isFinite(options.delayMs) ? options.delayMs : ACK_DELAY_MS;
      const random = typeof options.random === "function" ? options.random : Math.random;
      const schedule = options.schedule || ((run, ms) => setTimeout(run, ms));
      const clear = options.clear || ((timer) => clearTimeout(timer));
      const acknowledge =
        typeof options.acknowledge === "function" ? options.acknowledge : () => {};
      const log = typeof options.log === "function" ? options.log : () => {};

      let timer = null;
      let settled = false;

      /**
       * Drop a pending acknowledgment. A settled one is left alone, so a turn
       * that acknowledged itself and then hears the reply start is silent.
       * @param {string} reason
       */
      function cancel(reason) {
        if (settled) return;
        settled = true;
        if (timer === null) return;
        clear(timer);
        timer = null;
        log("acknowledgment cancelled (" + (reason || "no reason given") + ")");
      }

      /** Start this turn's timer; a second call is inert. */
      function start() {
        if (settled || timer !== null) return;
        if (!phrases.length) {
          settled = true;
          return;
        }
        timer = schedule(() => {
          timer = null;
          if (settled) return;
          settled = true;
          const drawn = Number(random());
          const at = Number.isFinite(drawn) ? Math.floor(drawn * phrases.length) : 0;
          const index = Math.max(0, Math.min(phrases.length - 1, at));
          log("acknowledging the wait");
          acknowledge(phrases[index]);
        }, delayMs);
      }

      return { start, cancel };
    }
  '';

  # picrophone's conversational follow-up window. Ordinary speech needs no wake
  # phrase for one minute after a reply's playback finished, because a
  # conversational follow-up is the common next utterance. The installPhase
  # below writes this file beside mac.ts, and the
  # `picrophone-follow-up-window` check runs this exact text under `node --test`.
  #
  # The module owns only when the window is open; what opens it (a reply, never
  # an acknowledgment) and what closes it (a new turn, a barge-in, voice off) is
  # index.ts's business.
  # No template literals or `${` anywhere, so nothing here needs Nix escaping.
  picrophoneFollowUpWindow = ''
    // The window after a reply in which spoken input needs no wake phrase.
    //
    // The mic stays open once a reply has been read aloud, and answering back
    // is the common next utterance, so one minute of ordinary speech is
    // accepted without a wake phrase. Only a reply opens the window: an
    // acknowledgment is not a reply. Every completed reply restarts the
    // minute, and a new turn, a barge-in or leaving voice mode closes it.
    // Outside the window the wake gate is unchanged.

    /** How long spoken input needs no wake phrase after a reply, in ms. */
    export const FOLLOW_UP_WINDOW_MS = 60000;

    /**
     * @typedef {object} FollowUpWindowOptions
     * @property {number} [windowMs] How long the window stays open.
     * @property {() => number} [now] Clock override for tests.
     * @property {(run: () => void, ms: number) => unknown} [schedule] Clock override for tests.
     * @property {(timer: unknown) => void} [clear] Clock override for tests.
     * @property {(message: string) => void} [log] Diagnostic trace sink.
     */

    /**
     * @param {FollowUpWindowOptions} [options]
     */
    export function createFollowUpWindow(options = {}) {
      const windowMs = Number.isFinite(options.windowMs) ? options.windowMs : FOLLOW_UP_WINDOW_MS;
      const now = typeof options.now === "function" ? options.now : () => Date.now();
      const schedule = options.schedule || ((run, ms) => setTimeout(run, ms));
      const clear = options.clear || ((timer) => clearTimeout(timer));
      const log = typeof options.log === "function" ? options.log : () => {};

      let timer = null;
      let expiresAt = 0;
      // Every arm and every close invalidates the expiry scheduled before it,
      // so a timer that outlived its own window can never touch the next one.
      let generation = 0;

      /**
       * Close the window. A closed window stays closed: a stale expiry callback
       * is ignored rather than reported.
       * @param {string} reason
       */
      function close(reason) {
        const wasOpen = timer !== null;
        generation += 1;
        if (timer !== null) {
          clear(timer);
          timer = null;
        }
        expiresAt = 0;
        if (wasOpen) log("follow-up window closed (" + (reason || "no reason given") + ")");
      }

      /** Open the window, restarting the minute if it was already open. */
      function arm() {
        if (timer !== null) clear(timer);
        generation += 1;
        const token = generation;
        expiresAt = now() + windowMs;
        timer = schedule(() => {
          if (token !== generation) return;
          timer = null;
          expiresAt = 0;
          log("follow-up window expired");
        }, windowMs);
        log("follow-up window open for " + windowMs + "ms");
      }

      /** Whether ordinary speech is a request right now. */
      function isOpen() {
        return timer !== null && now() < expiresAt;
      }

      return { arm, close, isOpen };
    }
  '';

  # picrophone's system-engine voice settings. `picrophone.json`'s `tts.system`
  # carries the AVSpeech voice identifier and the speaking rate as a factor of the
  # engine's own default; this resolves them (and the wake phrases) so an older or
  # hand-edited file keeps working, and nothing here ever trusts a value the
  # schema would have rejected. The
  # installPhase below writes this file beside mac.ts, and the
  # `picrophone-voice-settings` check runs this exact text under `node --test`.
  # No template literals or `${` anywhere, so nothing here needs Nix escaping.
  picrophoneVoiceConfig = ''
    // Voice settings resolved from picrophone.json.
    //
    // The config file is validated all-or-nothing by the extension's schema, but
    // this module never trusts that: an older file (written before `tts.system`
    // and `wake` existed), a hand-edited one, and a file the agent rewrote all
    // reach it. Every field is resolved independently, and anything unusable
    // falls back to the default rather than failing the session.

    import { resolveWakePhrases, DEFAULT_WAKE_PHRASES } from "./wake-phrases.mjs";

    /**
     * The rate this stack asks for when none is configured: 1.3 times the
     * engine's own default speaking rate.
     */
    export const DEFAULT_TTS_RATE = 1.3;

    /**
     * The AVSpeech voice this stack speaks with when none is configured: the
     * compact en-GB "Daniel" voice installed on the host. It is this session's
     * own `--voice`, never a system-wide macOS voice setting, and a configured
     * `tts.system.voice` always wins over it.
     */
    export const DEFAULT_TTS_VOICE = "com.apple.voice.compact.en-GB.Daniel";

    /**
     * The factors a configured rate may name, as a multiple of the engine's own
     * default rate. The host helper accepts the same window, and translates the
     * factor into the units each engine's own `--rate` takes: an absolute
     * AVSpeechUtterance rate for `av` (0.5 by default, clamped to 0..1) and whole
     * words per minute for `say` (175 by default).
     */
    export const TTS_RATE_MIN = 0.5;
    export const TTS_RATE_MAX = 2.0;

    /** The engines whose speaking rate `tts.system.rate` reaches. */
    const RATE_ENGINES = ["av", "say"];

    /**
     * The voice and rate the system provider should speak with, plus the wake
     * phrases this session listens for.
     * @param {unknown} config A parsed picrophone.json, or nothing at all.
     * @returns {{ voice: string, rate: number, wakePhrases: string[] }}
     */
    export function resolveVoiceSettings(config) {
      const root = config && typeof config === "object" ? config : {};
      const tts = root.tts && typeof root.tts === "object" ? root.tts : {};
      const system = tts.system && typeof tts.system === "object" ? tts.system : {};
      const wake = root.wake && typeof root.wake === "object" ? root.wake : {};
      return {
        voice: normalizeVoice(system.voice),
        rate: normalizeRate(system.rate),
        wakePhrases: resolveWakePhrases(wake.phrases),
      };
    }

    /**
     * A speaking rate as the provider should pass it on: the configured factor
     * inside the supported window, the stack's default otherwise.
     * @param {unknown} value
     * @returns {number}
     */
    export function normalizeRate(value) {
      const rate = typeof value === "number" ? value : Number.NaN;
      if (!Number.isFinite(rate) || rate < TTS_RATE_MIN || rate > TTS_RATE_MAX) {
        return DEFAULT_TTS_RATE;
      }
      return rate;
    }

    /**
     * A configured voice identifier, or the stack's default voice when none is
     * configured: an older file that never named a voice, and a hand-edited one
     * with a blank or non-string value, both speak with the default rather than
     * with whatever the engine happens to pick.
     * @param {unknown} value
     * @returns {string}
     */
    function normalizeVoice(value) {
      if (typeof value !== "string") return DEFAULT_TTS_VOICE;
      const voice = value.trim();
      return voice ? voice : DEFAULT_TTS_VOICE;
    }

    /**
     * One line describing what the session speaks with, for notices.
     * @param {{ voice?: string, rate: number, wakePhrases: string[] }} settings
     * @param {unknown} [engine] The configured `tts.engine`, if any.
     * @returns {string}
     */
    export function describeVoiceSettings(settings, engine) {
      return [
        describeRate(settings.rate, engine),
        settings.voice ? "voice " + settings.voice : "engine default voice",
        "wake " + (settings.wakePhrases.length ? settings.wakePhrases.join(", ") : DEFAULT_WAKE_PHRASES.join(", ")),
      ].join(", ");
    }

    /**
     * The rate as a notice states it. Only a pinned `av` or `say` engine is
     * claimed to use it: qwen has no rate control, and an auto or unpinned engine
     * may resolve to one that has none.
     * @param {number} rate
     * @param {unknown} engine
     * @returns {string}
     */
    function describeRate(rate, engine) {
      if (RATE_ENGINES.includes(engine)) return "rate " + rate + "x";
      return "rate " + rate + "x (only av and say have a rate)";
    }
  '';

  # picrophone's speech output. A sandboxed `pi` cannot run the synth, so
  # speak() asks the launcher's host helper to run `picrophone tts` as the
  # invoking user with the text on the child's stdin. The installPhase below
  # writes this file beside picrophone's mac.ts, which drives it exactly like the
  # child process it replaces; the `picrophone-tts-playback` check runs this exact
  # text under `node --test`.
  #
  # The spoken text leaves the process in exactly one place, the authenticated
  # request body: it is never in argv, never in the helper's environment, never
  # in a log line and never in an error.
  # No template literals anywhere, so nothing here needs Nix escaping.
  picrophoneTtsPlayback = ''
    // Speech output through the host-side voice helper.
    //
    // The sandboxed process cannot run the synth: the launcher instead runs
    // voice-launch-helper as the invoking user, and the helper runs the pinned
    // Picrophone.app bundle's own `picrophone tts` binary. There is deliberately
    // no direct-spawn fallback: without the helper this module reports what to do
    // instead.
    //
    // The returned handle is driven exactly like the child process speak() used to
    // spawn: the text goes in through stdin, "close" carries status 0 once the
    // audio finished, "error" carries a bounded reason when it did not, and
    // kill() stops the playback. The connection to the helper stays open until
    // the audio has finished, which is what makes "close" mean "played", not
    // "request accepted".

    import { EventEmitter } from "node:events";
    import { connect as netConnect } from "node:net";

    /** Environment variables the launcher exports into the session. */
    export const TTS_PLAYBACK_SOCKET_VAR = "PI_VOICE_LAUNCH_SOCKET";
    export const TTS_PLAYBACK_TOKEN_VAR = "PI_VOICE_LAUNCH_TOKEN";

    /** Bound on the helper's answer, in characters. */
    export const TTS_PLAYBACK_RESPONSE_LIMIT = 4096;

    /** Longest helper reason quoted in a warning. */
    const REASON_LIMIT = 200;

    /** The one message a session without the host helper reports. */
    export const TTS_PLAYBACK_NOT_ENABLED =
      "voice output is not enabled for this session: relaunch it as `nix run .#start-agent -- --voice` (macOS, foreground only)";

    /**
     * @typedef {object} TtsPlaybackOptions
     * @property {string} text The text to speak: it travels on stdin only.
     * @property {string} [engine] Engine hint (av, say, qwen); omitted for auto.
     * @property {string} [voiceId] AVSpeech voice or a Qwen3 speaker id.
     * @property {number} [rate] Speaking rate, as a multiple of the engine's own
     * default (1.0); the host helper translates it into that engine's own units.
     * @property {Record<string, string | undefined>} [env] Environment source.
     * @property {(message: string) => void} [log] Diagnostic trace sink.
     * @property {(path: string) => any} [connect] Transport override for tests.
     * @property {(run: () => void, ms: number) => unknown} [schedule] Clock override for tests.
     */

    /**
     * @param {TtsPlaybackOptions} options
     */
    export function requestTtsPlayback(options = {}) {
      const emitter = new EventEmitter();
      const log = options.log || (() => {});
      const env = options.env || process.env;
      const schedule = options.schedule || ((run, ms) => setTimeout(run, ms));
      const connect = options.connect || ((path) => netConnect({ path }));
      const text = typeof options.text === "string" ? options.text : "";
      const socketPath = env[TTS_PLAYBACK_SOCKET_VAR] || "";
      const token = env[TTS_PLAYBACK_TOKEN_VAR] || "";

      /** @type {any} */
      let socket = null;
      let settled = false;

      /** @param {Error | null} error */
      const settle = (error) => {
        if (settled) return;
        settled = true;
        if (socket) {
          try {
            socket.destroy();
          } catch {}
        }
        if (error) {
          log("tts playback failed: " + error.message);
          emitter.emit("error", error);
          return;
        }
        log("tts playback finished");
        emitter.emit("close", 0, null);
      };

      /**
       * Report one failure. Deferred, so the listeners attached after this call
       * are already in place.
       * @param {Error} error
       */
      const fail = (error) => {
        if (settled) return;
        schedule(() => settle(error), 0);
      };

      /** @param {unknown} value */
      const speak = (value) => {
        if (settled) return;
        const spoken = typeof value === "string" ? value : text;
        if (!socketPath || !token) {
          fail(new Error(TTS_PLAYBACK_NOT_ENABLED));
          return;
        }
        let opened;
        try {
          opened = connect(socketPath);
        } catch (error) {
          fail(new Error("could not reach the voice helper: " + describe(error)));
          return;
        }
        socket = opened;
        let answer = "";

        socket.setEncoding("utf8");
        socket.on("connect", () => {
          /** @type {{ token: string, tts: Record<string, string | number> }} */
          const request = { token, tts: { text: spoken } };
          if (options.engine) request.tts.engine = String(options.engine);
          if (options.voiceId) request.tts.voice = String(options.voiceId);
          if (Number.isFinite(options.rate)) request.tts.rate = Number(options.rate);
          const size = spoken.length;
          log("tts playback requested (" + size + " characters)");
          socket.write(JSON.stringify(request) + "\n");
        });
        socket.on("data", (chunk) => {
          answer += String(chunk);
          if (answer.length > TTS_PLAYBACK_RESPONSE_LIMIT) {
            fail(new Error("the voice helper's answer was larger than " + TTS_PLAYBACK_RESPONSE_LIMIT + " characters"));
            return;
          }
          const newline = answer.indexOf("\n");
          if (newline < 0) return;
          let parsed;
          try {
            parsed = JSON.parse(answer.slice(0, newline));
          } catch {
            fail(new Error("the voice helper's answer is not JSON"));
            return;
          }
          if (parsed && parsed.ok === true) {
            settle(null);
            return;
          }
          const reason = String((parsed && parsed.error) || "no reason given").slice(0, REASON_LIMIT);
          fail(new Error("the voice helper refused the playback: " + reason));
        });
        socket.on("error", (error) => {
          fail(new Error("could not reach the voice helper: " + describe(error)));
        });
        socket.on("close", () => {
          fail(new Error("the voice helper closed the connection before the playback finished"));
        });
      };

      const handle = {
        /** The child-shaped stdin speak() writes the text into. */
        stdin: {
          on() {},
          /** @param {unknown} value */
          end(value) {
            speak(value);
          },
        },
        /** No stderr: the helper never hands the synth's output back. */
        stderr: null,
        /**
         * @param {string} event
         * @param {(...args: any[]) => void} listener
         */
        on(event, listener) {
          emitter.on(event, listener);
          return handle;
        },
        /** @param {string} [signal] */
        kill(signal) {
          if (settled) return;
          settled = true;
          if (socket) {
            try {
              socket.destroy();
            } catch {}
          }
          const name = String(signal || "SIGTERM");
          log("tts playback stopped (" + name + ")");
          emitter.emit("close", null, name);
        },
      };
      return handle;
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

      # ---- picrophone: playback diagnostics for the tts child --------------
      # The synth used to run INSIDE the sandbox and its stderr was ignored, so a
      # synth that exits nonzero, dies on a signal or wedges until the safety cap
      # read as a reply that had played. The playback itself now belongs to the
      # host helper (see the tts-playback patch below): what stays here is the
      # outcome reporting, one warning per failed utterance. The module comes from
      # picrophoneTtsDiagnostics above (run by the `picrophone-tts-diagnostics`
      # check); mac.ts only gets the wiring edits below, and the warning travels
      # back through the TTS provider that started the utterance
      # (SpeakOptions.warn) to Pi's UI.
      cp ${pkgs.writeText "tts-diagnostics.mjs" picrophoneTtsDiagnostics} "$macDir/tts-diagnostics.mjs"

      substituteInPlace "$macTs" \
        --replace $'from "../protocol";' \
          $'from "../protocol";\nimport { createTtsRun, redactSpokenText } from "./tts-diagnostics.mjs";\nimport { requestTtsPlayback } from "./tts-playback.mjs";'

      # SpeakOptions carries the warn sink and the speaking rate, so speak() can
      # report and the system engine can be paced.
      substituteInPlace "$macTs" \
        --replace $'export function speak(text: string, opts: { engine?: string; voiceId?: string } = {}): SpeakHandle {' \
          $'export function speak(text: string, opts: { engine?: string; voiceId?: string; rate?: number; warn?: (message: string) => void } = {}): SpeakHandle {'

      # ---- picrophone: speak() goes through the host helper ----------------
      # The sandbox cannot run the synth, so the argv build-up and the local
      # child are replaced by one authenticated request to the helper, which runs
      # the pinned binary as the invoking user. The module comes from
      # picrophoneTtsPlayback above (run by the `picrophone-tts-playback` check).
      cp ${pkgs.writeText "tts-playback.mjs" picrophoneTtsPlayback} "$macDir/tts-playback.mjs"

      # The local command line goes first: `args` is what the two pushes below
      # fill in, and the request that replaces it needs neither. They are matched
      # as one contiguous block because startStt() launches Picrophone.app with
      # the same `--engine` push, one level deeper, which a single-line needle
      # would strip from the STT launch as well.
      substituteInPlace "$macTs" \
        --replace $'\tconst args = ["tts"];\n\tif (opts.engine) args.push("--engine", opts.engine);\n\tif (opts.voiceId) args.push("--voice", opts.voiceId);' \
          $'\t// The text, the engine and the voice travel to the host helper, never to\n\t// a local child: nothing in the sandbox can run the synth.'

      substituteInPlace "$macTs" \
        --replace $'\tconst child = spawn(BIN, args, { stdio: ["pipe", "ignore", "ignore"] });' \
          $'\tconst child = requestTtsPlayback({\n\t\ttext,\n\t\tengine: opts.engine,\n\t\tvoiceId: opts.voiceId,\n\t\trate: opts.rate,\n\t\tlog,\n\t});'

      # One diagnostics run per utterance, bounded by the existing safety timer.
      substituteInPlace "$macTs" \
        --replace $'\tconst safetyMs = Math.min(120_000, Math.max(15_000, text.length * 250));' \
          $'\tconst safetyMs = Math.min(120_000, Math.max(15_000, text.length * 250));\n\tconst tts = createTtsRun({\n\t\ttimeoutMs: safetyMs,\n\t\tengine: opts.engine,\n\t\twarn: opts.warn,\n\t\tlog,\n\t\tredact: redactSpokenText(text),\n\t});\n\ttts.track(child);'

      # The safety timer is a timeout, not a playback that ended: report it before
      # the SIGKILL whose close event would otherwise be reported instead.
      substituteInPlace "$macTs" \
        --replace $'\t\t\t\tchild.kill("SIGKILL");' \
          $'\t\t\t\ttts.timedOut();\n\t\t\t\tchild.kill("SIGKILL");'

      # The child's outcome comes from `close`, so stderr has been drained and its
      # tail is quotable. `exit` still resolves the handle, as it always did.
      substituteInPlace "$macTs" \
        --replace $'\t\tchild.on("close", finish);' \
          $'\t\tchild.on("close", (code, signal) => {\n\t\t\ttts.exited(code, signal);\n\t\t\tfinish();\n\t\t});'

      substituteInPlace "$macTs" \
        --replace $'\t\tchild.on("error", finish);' \
          $'\t\tchild.on("error", (e) => {\n\t\t\ttts.spawnFailed(e);\n\t\t\tfinish();\n\t\t});'

      # kill() is barge-in or voice-off, never a failure.
      substituteInPlace "$macTs" \
        --replace $'\t\t\t\tchild.kill("SIGTERM");' \
          $'\t\t\t\ttts.stopped();\n\t\t\t\tchild.kill("SIGTERM");'

      # Every caller of speak() has to carry the sink: the interface field, the two
      # providers that wrap it, and index.ts, which alone holds the UI.
      protocolTs="$out/node_modules/picrophone/extension/voice/protocol.ts"
      substituteInPlace "$protocolTs" \
        --replace $'\tengine?: string;' \
          $'\tengine?: string;\n\t/**\n\t * Speaking rate as a multiple of the engine\'s own default (1.0).\n\t * The macOS system provider passes it to the host helper, which translates it\n\t * into the units picrophone\'s --rate takes for that engine: an absolute\n\t * AVSpeechUtterance rate for av (0.5 by default, clamped to 0..1), whole words\n\t * per minute for say (175 by default). qwen has no rate control, so a rate is\n\t * never claimed for it.\n\t */\n\trate?: number;\n\t/**\n\t * Sink for the single warning a failed playback produces: a nonzero exit,\n\t * an unexpected signal, a spawn failure or a timeout. Omitted by callers\n\t * that cannot report one.\n\t */\n\twarn?: (message: string) => void;'

      systemTs="$out/node_modules/picrophone/extension/voice/tts/system.ts"
      substituteInPlace "$systemTs" \
        --replace $'\t\treturn speak(text, { engine, voiceId: opts.voiceId });' \
          $'\t\treturn speak(text, { engine, voiceId: opts.voiceId, rate: opts.rate, warn: opts.warn });'

      qwenTs="$out/node_modules/picrophone/extension/voice/tts/qwen.ts"
      substituteInPlace "$qwenTs" \
        --replace $'\t\treturn speak(text, { engine: "qwen", voiceId: opts.voiceId || DEFAULT_QWEN_VOICE });' \
          $'\t\treturn speak(text, { engine: "qwen", voiceId: opts.voiceId || DEFAULT_QWEN_VOICE, warn: opts.warn });'

      indexTs="$out/node_modules/picrophone/extension/index.ts"
      substituteInPlace "$indexTs" \
        --replace $'\t\tconst prov = registry.tts.get(id);' \
          $'\t\tconst warn = (message: string) => ctx.ui.notify("picrophone: " + message, "error");\n\t\tconst prov = registry.tts.get(id);'
      substituteInPlace "$indexTs" \
        --replace $'\t\t\t? prov.speak(text, { voiceId: cfg.tts.qwen.voice })' \
          $'\t\t\t? prov.speak(text, { voiceId: cfg.tts.qwen.voice, warn })'
      substituteInPlace "$indexTs" \
        --replace $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine });' \
          $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine, warn });'

      # Fail loudly on any drift, above all a version bump that rewrote speak().
      for needle in \
        'from "./tts-diagnostics.mjs"' \
        'from "./tts-playback.mjs"' \
        'createTtsRun({' \
        'warn: opts.warn' \
        'redact: redactSpokenText(text)' \
        'requestTtsPlayback({' \
        'tts.track(child);' \
        'tts.exited(code, signal);' \
        'tts.spawnFailed(e);' \
        'tts.timedOut();' \
        'tts.stopped();'
      do
        grep -Fq "$needle" "$macTs" || {
          echo "ERROR: extra-extensions.nix: the picrophone tts-diagnostics patch did not apply ('$needle' absent)." >&2
          echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new mac.ts." >&2
          exit 1
        }
      done

      grep -Fq 'warn?: (message: string) => void;' "$protocolTs" || {
        echo "ERROR: extra-extensions.nix: SpeakOptions still has no warn sink." >&2
        exit 1
      }
      for provider in "$systemTs" "$qwenTs"; do
        grep -Fq 'warn: opts.warn' "$provider" || {
          echo "ERROR: extra-extensions.nix: $provider does not pass the warn sink to speak()." >&2
          exit 1
        }
      done
      grep -Fq 'ctx.ui.notify("picrophone: " + message, "error")' "$indexTs" || {
        echo "ERROR: extra-extensions.nix: index.ts does not route the tts warning to Pi's UI." >&2
        exit 1
      }
      [ "$(grep -Fc 'warn })' "$indexTs")" = 2 ] || {
        echo "ERROR: extra-extensions.nix: not both speak() calls in index.ts carry the warn sink." >&2
        exit 1
      }

      # The synth itself never runs in the sandbox any more: speak() builds no
      # command line of its own.
      ! grep -Fq 'args.push("--voice", opts.voiceId);' "$macTs" || {
        echo "ERROR: extra-extensions.nix: mac.ts still builds the tts command line inside the sandbox." >&2
        exit 1
      }

      # startStt() keeps its own `--engine` push: speak()'s command line is the
      # only one this patch removes.
      grep -Fq $'\t\tif (opts.engine) args.push("--engine", opts.engine);' "$macTs" || {
        echo "ERROR: extra-extensions.nix: mac.ts lost startStt()'s --engine push (the tts patch over-matched)." >&2
        exit 1
      }

      # Spoken text stays out of the log file, and out of the modules' hands.
      ! grep -Eq 'log\([^)]*text' "$macTs" || {
        echo "ERROR: extra-extensions.nix: mac.ts logs the spoken text." >&2
        exit 1
      }
      ! grep -Eq 'log\([^)]*(text|spoken)' "$macDir/tts-playback.mjs" || {
        echo "ERROR: extra-extensions.nix: tts-playback.mjs logs the spoken text." >&2
        exit 1
      }
      ! grep -Fq 'appendFileSync' "$macDir/tts-diagnostics.mjs" || {
        echo "ERROR: extra-extensions.nix: tts-diagnostics.mjs persists to disk." >&2
        exit 1
      }

      # ---- picrophone: voice/rate config, wake phrases, acknowledgment -----
      # The three modules come from picrophoneVoiceConfig, picrophoneWakePhrases
      # and picrophoneAckTimer above (each run by its own check); index.ts gets
      # the wiring edits below, and nothing here changes what is logged.
      cp ${pkgs.writeText "wake-phrases.mjs" picrophoneWakePhrases} "$macDir/wake-phrases.mjs"
      cp ${pkgs.writeText "voice-config.mjs" picrophoneVoiceConfig} "$macDir/voice-config.mjs"
      cp ${pkgs.writeText "ack-timer.mjs" picrophoneAckTimer} "$macDir/ack-timer.mjs"

      substituteInPlace "$indexTs" \
        --replace $'import { registry, isError } from "./voice/registry";' \
          $'import { registry, isError } from "./voice/registry";\nimport { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { DEFAULT_WAKE_PHRASES, detectWake, parseWakeArgument } from "./voice/native/wake-phrases.mjs";\nimport {\n\tDEFAULT_TTS_RATE,\n\tDEFAULT_TTS_VOICE,\n\tTTS_RATE_MAX,\n\tTTS_RATE_MIN,\n\tdescribeVoiceSettings,\n\tresolveVoiceSettings,\n} from "./voice/native/voice-config.mjs";'

      # `tts.system` (voice + rate) and `wake` (phrases) join the on-disk shape as
      # optional sections, so a file written before they existed stays valid.
      substituteInPlace "$indexTs" \
        --replace $'\t\tqwen: Type.Object({ voice: StringEnum(QWEN_SPEAKERS) }),\n\t}),\n});' \
          $'\t\tqwen: Type.Object({ voice: StringEnum(QWEN_SPEAKERS) }),\n\t\tsystem: Type.Optional(\n\t\t\tType.Object({\n\t\t\t\tvoice: Type.Optional(Type.String({ minLength: 1, maxLength: 64 })),\n\t\t\t\trate: Type.Optional(Type.Number({ minimum: TTS_RATE_MIN, maximum: TTS_RATE_MAX })),\n\t\t\t}),\n\t\t),\n\t}),\n\twake: Type.Optional(\n\t\tType.Object({\n\t\t\tphrases: Type.Optional(\n\t\t\t\tType.Array(Type.String({ minLength: 1, maxLength: 40 }), { minItems: 1, maxItems: 4 }),\n\t\t\t),\n\t\t}),\n\t),\n});'

      # The documented file a first run seeds carries the new sections.
      substituteInPlace "$indexTs" \
        --replace $'\ttts: { engine: "av", qwen: { voice: DEFAULT_QWEN_VOICE as QwenVoice } },\n};' \
          $'\ttts: {\n\t\tengine: "av",\n\t\tsystem: { voice: DEFAULT_TTS_VOICE, rate: DEFAULT_TTS_RATE },\n\t\tqwen: { voice: DEFAULT_QWEN_VOICE as QwenVoice },\n\t},\n\twake: { phrases: DEFAULT_WAKE_PHRASES.slice() },\n};'

      # Upstream's looping hum gives way to one spoken acknowledgment per turn,
      # and the wake phrases and system voice settings are resolved where the
      # utterance and the playback are decided.
      substituteInPlace "$indexTs" \
        --replace $'\t// Hum (thinking sound).\n\tlet humming: { kill: () => void } | null = null;' \
          $'\t// One spoken acknowledgment per thinking turn (see ack-timer.mjs): the timer\n\t// fires only when no reply has started speaking within ACK_DELAY_MS, which is\n\t// what upstream\'s looping hum used to cover.\n\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;\n\n\t// Spoken wake phrases: `/wake` overrides them for this session, and otherwise\n\t// picrophone.json\'s `wake.phrases` are re-read per utterance so an edit\n\t// applies without restarting voice mode.\n\tlet wakeOverride: string[] | null = null;\n\tfunction wakePhrases(): string[] {\n\t\treturn wakeOverride ?? resolveVoiceSettings(readConfig().config).wakePhrases;\n\t}\n\n\t// The system engine\'s voice and rate, from picrophone.json\'s `tts.system`;\n\t// an unset voice is the stack\'s own default, never the engine\'s pick.\n\tfunction systemSpeak(): { voiceId: string; rate: number } {\n\t\tconst settings = resolveVoiceSettings(cfg);\n\t\treturn { voiceId: settings.voice, rate: settings.rate };\n\t}'

      substituteInPlace "$indexTs" \
        --replace $'\tfunction stopHum() {\n\t\thumming?.kill();\n\t\thumming = null;\n\t}' \
          $'\tfunction stopAcknowledgment(reason: string) {\n\t\tack?.cancel(reason);\n\t\tack = null;\n\t}\n\n\t// Start this turn\'s acknowledgment timer, dropping a previous turn\'s pending\n\t// one. The phrase is spoken through the reply queue, so two sounds never\n\t// overlap and a barge-in cancels it like any other playback.\n\tfunction startAcknowledgment(ctx: ExtensionContext) {\n\t\tstopAcknowledgment("the turn restarted");\n\t\tconst next = createAcknowledgment({\n\t\t\tdelayMs: ACK_DELAY_MS,\n\t\t\trandom: Math.random,\n\t\t\tacknowledge: (phrase) => enqueueSpeak(phrase, ctx),\n\t\t});\n\t\tack = next;\n\t\tnext.start();\n\t}'

      # A reply that speaks first is its own acknowledgment.
      substituteInPlace "$indexTs" \
        --replace $'\t\tif (!spoken) return;\n\t\tspeakQueue.push(spoken);' \
          $'\t\tif (!spoken) return;\n\t\tstopAcknowledgment("the reply started speaking");\n\t\tspeakQueue.push(spoken);'

      substituteInPlace "$indexTs" \
        --replace $'\t\tstopHum(); // reading aloud takes over from the thinking sound' \
          $'\t\tstopAcknowledgment("the reply started speaking");'
      substituteInPlace "$indexTs" \
        --replace $'\t\tclearSpeakQueue();\n\t\tstopHum();' \
          $'\t\tclearSpeakQueue();\n\t\tstopAcknowledgment("speech was interrupted");'
      substituteInPlace "$indexTs" \
        --replace $'\t\tstopHum();\n\t\tclearSpeakQueue();' \
          $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tclearSpeakQueue();'
      substituteInPlace "$indexTs" \
        --replace $'\t\tif (!humming) humming = cues?.hum() ?? null;' \
          $'\t\tstartAcknowledgment(ctx);'
      substituteInPlace "$indexTs" \
        --replace $'\t\t\tstopHum();' \
          $'\t\t\tstopAcknowledgment("the turn ended");'

      # Silence while our own audio plays is our echo, so only a wake phrase
      # interrupts it; the words after the phrase become the new utterance.
      substituteInPlace "$indexTs" \
        --replace $'\t\t\t\tif (muted) break; // our own TTS echo — never mute or send from it' \
          $'\t\t\t\tif (muted) {\n\t\t\t\t\tconst interruption = detectWake(text, wakePhrases(), "anywhere");\n\t\t\t\t\tif (!interruption.heard || !interruption.rest) break;\n\t\t\t\t\thandleStop(ctx);\n\t\t\t\t\tvoid deliverSpoken(`''${MIC_PREFIX}''${interruption.rest}`, ctx);\n\t\t\t\t\tbreak;\n\t\t\t\t}'

      # A fresh utterance has to open with a wake phrase; what follows it is the
      # request, word for word.
      substituteInPlace "$indexTs" \
        --replace $'\t\t\t\tvoid deliverSpoken(`''${MIC_PREFIX}''${text}`, ctx);' \
          $'\t\t\t\tconst wake = detectWake(text, wakePhrases(), "start");\n\t\t\t\tif (!wake.heard) break;\n\t\t\t\tif (!wake.rest) {\n\t\t\t\t\t// The phrase alone is not a request: acknowledge it and keep listening.\n\t\t\t\t\tplayChime("blip");\n\t\t\t\t\tbreak;\n\t\t\t\t}\n\t\t\t\tvoid deliverSpoken(`''${MIC_PREFIX}''${wake.rest}`, ctx);'

      # Session-changeable wake phrases, without leaving voice mode.
      substituteInPlace "$indexTs" \
        --replace $'\t// Toggle mic mute without leaving voice mode (same effect as saying\n\t// "mute"/"unmute"). No-op unless voice mode is on.\n\tpi.registerCommand("mute", {' \
          $'\t// Show or set the spoken wake phrases. `/wake reset` drops the session\n\t// override and goes back to picrophone.json.\n\tpi.registerCommand("wake", {\n\t\tdescription: "Show or set the spoken wake phrases (default: jarvis).",\n\t\thandler: async (args, ctx) => {\n\t\t\tconst arg = (args || "").trim();\n\t\t\tif (!arg) {\n\t\t\t\tctx.ui.notify("Wake phrases: " + wakePhrases().join(", ") + ".", "info");\n\t\t\t\treturn;\n\t\t\t}\n\t\t\tif (arg === "reset") {\n\t\t\t\twakeOverride = null;\n\t\t\t\tctx.ui.notify("Wake phrases: " + wakePhrases().join(", ") + ".", "info");\n\t\t\t\treturn;\n\t\t\t}\n\t\t\tconst parsed = parseWakeArgument(arg);\n\t\t\tif (!parsed.ok) {\n\t\t\t\tctx.ui.notify("picrophone: " + parsed.error, "error");\n\t\t\t\treturn;\n\t\t\t}\n\t\t\twakeOverride = parsed.phrases;\n\t\t\tctx.ui.notify("Wake phrases: " + parsed.phrases.join(", ") + ".", "info");\n\t\t},\n\t});\n\n\t// Toggle mic mute without leaving voice mode (same effect as saying\n\t// "mute"/"unmute"). No-op unless voice mode is on.\n\tpi.registerCommand("mute", {'

      # The system engine speaks with the configured voice and rate.
      substituteInPlace "$indexTs" \
        --replace $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine, warn });' \
          $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine, ...systemSpeak(), warn });'

      # Turning voice on states what it will listen for and speak with, so the
      # wake phrase and the voice are discoverable without the config file.
      substituteInPlace "$indexTs" \
        --replace $'\t\t\tctx.ui.notify("Voice on — speak, sends on pause.", "info");' \
          $'\t\t\tctx.ui.notify(\n\t\t\t\t\t"Voice on — say the wake phrase, then your request. " +\n\t\t\t\t\t\tdescribeVoiceSettings(resolveVoiceSettings(cfg), cfg.tts.engine),\n\t\t\t\t\t"info",\n\t\t\t\t);'

      for needle in \
        'from "./voice/native/ack-timer.mjs"' \
        'from "./voice/native/wake-phrases.mjs"' \
        'from "./voice/native/voice-config.mjs"' \
        'startAcknowledgment(ctx);' \
        'stopAcknowledgment("speech was interrupted");' \
        'stopAcknowledgment("the reply started speaking");' \
        'stopAcknowledgment("the turn ended");' \
        'stopAcknowledgment("voice mode stopped");' \
        'detectWake(text, wakePhrases(), "start")' \
        'detectWake(text, wakePhrases(), "anywhere")' \
        'pi.registerCommand("wake", {' \
        '...systemSpeak(), warn' \
        'describeVoiceSettings(resolveVoiceSettings(cfg), cfg.tts.engine)' \
        'voiceId: settings.voice, rate: settings.rate' \
        'DEFAULT_TTS_VOICE,' \
        'system: { voice: DEFAULT_TTS_VOICE, rate: DEFAULT_TTS_RATE }' \
        'wake: { phrases: DEFAULT_WAKE_PHRASES.slice() }'
      do
        grep -Fq "$needle" "$indexTs" || {
          echo "ERROR: extra-extensions.nix: the picrophone voice-settings patch did not apply ('$needle' absent)." >&2
          echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new index.ts." >&2
          exit 1
        }
      done

      # The hum is gone, not merely unused: nothing starts or stops one any more.
      ! grep -Fq 'cues?.hum()' "$indexTs" || {
        echo "ERROR: extra-extensions.nix: index.ts still starts the hum." >&2
        exit 1
      }
      ! grep -Fq 'humming' "$indexTs" || {
        echo "ERROR: extra-extensions.nix: index.ts still tracks the hum." >&2
        exit 1
      }

      # The rate and the voice reach the helper, and never a local process.
      grep -Fq 'rate: opts.rate,' "$macTs" || {
        echo "ERROR: extra-extensions.nix: mac.ts does not hand the rate to the helper." >&2
        exit 1
      }
      grep -Fq 'rate?: number;' "$protocolTs" || {
        echo "ERROR: extra-extensions.nix: SpeakOptions still has no rate." >&2
        exit 1
      }
      grep -Fq 'rate: opts.rate, warn: opts.warn' "$systemTs" || {
        echo "ERROR: extra-extensions.nix: system.ts does not pass the rate to speak()." >&2
        exit 1
      }

      # ---- picrophone: the conversational follow-up window ------------------
      # Ordinary speech needs no wake phrase for one minute after a reply's
      # playback finished; see picrophoneFollowUpWindow above, and the
      # `picrophone-follow-up-window` check. The module is written beside mac.ts,
      # and index.ts only gets the wiring edits below.
      cp ${pkgs.writeText "follow-up-window.mjs" picrophoneFollowUpWindow} "$macDir/follow-up-window.mjs"

      substituteInPlace "$indexTs" \
        --replace $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";' \
          $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./voice/native/follow-up-window.mjs";'

      # One window, plus the per-turn record of whether a reply really spoke:
      # an acknowledgment is speech but not a reply, so a turn that only
      # acknowledged never opens the window.
      substituteInPlace "$indexTs" \
        --replace $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;' \
          $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;\n\n\t// Ordinary speech needs no wake phrase for one minute after a reply\'s\n\t// playback finished (see follow-up-window.mjs), and every completed reply\n\t// restarts that minute.\n\tconst followUp = createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS });\n\tlet replySpoken = false;\n\n\tfunction openFollowUp() {\n\t\tif (!replySpoken) return;\n\t\tfollowUp.arm();\n\t}'

      substituteInPlace "$indexTs" \
        --replace $'\tfunction enqueueSpeak(text: string, ctx: ExtensionContext) {\n\t\tconst spoken = toSpeakable(text);\n\t\tif (!spoken) return;\n\t\tstopAcknowledgment("the reply started speaking");' \
          $'\tfunction enqueueSpeak(\n\t\ttext: string,\n\t\tctx: ExtensionContext,\n\t\tkind: "reply" | "acknowledgment" = "reply",\n\t) {\n\t\tconst spoken = toSpeakable(text);\n\t\tif (!spoken) return;\n\t\tif (kind === "reply") replySpoken = true;\n\t\tstopAcknowledgment("the reply started speaking");'

      # The acknowledgment is queued as itself, which is what keeps it from
      # opening the window. It is still spoken through the reply queue.
      substituteInPlace "$indexTs" \
        --replace $'\t\t\tacknowledge: (phrase) => enqueueSpeak(phrase, ctx),' \
          $'\t\t\tacknowledge: (phrase) => enqueueSpeak(phrase, ctx, "acknowledgment"),'

      # The reply's playback finished with the turn handed back to the user: the
      # queue ran dry and the agent loop is done.
      substituteInPlace "$indexTs" \
        --replace $'\t\t\tif (!generating && state === "speaking") setState("listening", ctx);' \
          $'\t\t\tif (!generating && state === "speaking") {\n\t\t\t\tsetState("listening", ctx);\n\t\t\t\topenFollowUp();\n\t\t\t}'

      substituteInPlace "$indexTs" \
        --replace $'\t\tif (!speaking && speakQueue.length === 0) {\n\t\t\tstopAcknowledgment("the turn ended");' \
          $'\t\tif (!speaking && speakQueue.length === 0) {\n\t\t\tstopAcknowledgment("the turn ended");\n\t\t\topenFollowUp();'

      # A new turn, a barge-in and leaving voice mode each close it at once.
      substituteInPlace "$indexTs" \
        --replace $'\t\tgenerating = true;\n\t\tstreamedTurn = false;' \
          $'\t\tgenerating = true;\n\t\tstreamedTurn = false;\n\t\treplySpoken = false;\n\t\tfollowUp.close("the next turn started");'

      substituteInPlace "$indexTs" \
        --replace $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();' \
          $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tfollowUp.close("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();'

      substituteInPlace "$indexTs" \
        --replace $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tclearSpeakQueue();' \
          $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tfollowUp.close("voice mode stopped");\n\t\tclearSpeakQueue();'

      # Inside the window an utterance needs no wake phrase; outside it only a
      # wake phrase is heard, exactly as before.
      substituteInPlace "$indexTs" \
        --replace $'\t\t\t\tif (!wake.heard) break;' \
          $'\t\t\t\tif (!wake.heard) {\n\t\t\t\t\tif (!followUp.isOpen()) break;\n\t\t\t\t\tvoid deliverSpoken(`''${MIC_PREFIX}''${text}`, ctx);\n\t\t\t\t\tbreak;\n\t\t\t\t}'

      for needle in \
        'from "./voice/native/follow-up-window.mjs"' \
        'createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS })' \
        'if (kind === "reply") replySpoken = true;' \
        'enqueueSpeak(phrase, ctx, "acknowledgment")' \
        'if (!followUp.isOpen()) break;' \
        'followUp.close("the next turn started");' \
        'followUp.close("speech was interrupted");' \
        'followUp.close("voice mode stopped");' \
        'replySpoken = false;'
      do
        grep -Fq "$needle" "$indexTs" || {
          echo "ERROR: extra-extensions.nix: the picrophone follow-up window patch did not apply ('$needle' absent)." >&2
          echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new index.ts." >&2
          exit 1
        }
      done

      # Both places a reply's playback finishes arm the window, and nowhere else
      # does: a turn that only acknowledged one leaves it shut.
      [ "$(grep -Fc 'openFollowUp();' "$indexTs")" = 2 ] || {
        echo "ERROR: extra-extensions.nix: index.ts does not arm the follow-up window at both reply outcomes." >&2
        exit 1
      }
      [ "$(grep -Fc 'followUp.close(' "$indexTs")" = 3 ] || {
        echo "ERROR: extra-extensions.nix: index.ts does not close the follow-up window on a new turn, a barge-in and voice off." >&2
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
    picrophoneTtsDiagnostics
    picrophoneTtsPlayback
    picrophoneWakePhrases
    picrophoneAckTimer
    picrophoneFollowUpWindow
    picrophoneVoiceConfig
    ;
}
