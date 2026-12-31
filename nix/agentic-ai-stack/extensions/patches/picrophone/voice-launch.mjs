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
