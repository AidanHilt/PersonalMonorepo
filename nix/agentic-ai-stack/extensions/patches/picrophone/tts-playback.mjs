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
