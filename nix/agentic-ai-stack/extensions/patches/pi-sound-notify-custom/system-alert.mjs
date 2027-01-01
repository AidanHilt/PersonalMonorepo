import { connect as netConnect } from "node:net";

/** The one `sound_play` value that takes the fixed-alert path. */
export const SYSTEM_ALERT_FILE = "system-ping";

/** Environment variables the launcher exports into the session. */
export const SOUND_ALERT_SOCKET_VAR = "PI_SOUND_ALERT_SOCKET";
export const SOUND_ALERT_TOKEN_VAR = "PI_SOUND_ALERT_TOKEN";

/** Bound on the whole request/response exchange with the helper. */
export const SOUND_ALERT_TIMEOUT_MS = 10000;

/** Bound on the helper's answer, in characters. */
export const SOUND_ALERT_RESPONSE_LIMIT = 512;

/** The byte a terminal rings on Linux. */
export const SYSTEM_ALERT_BELL = "\u0007";

/** What the caller is told when nothing can raise an alert. */
export const SYSTEM_ALERT_NO_HELPER =
  "no host-side alert helper is reachable: this session was started without one (a shell session and a non-macOS host never get one)";

const ACCEPTED =
  "requested the fixed system alert -- the host helper returned success, which says nothing about whether it was audible";
const RUNG =
  "rang the terminal bell -- whether that is audible depends on the terminal emulator and its bell settings";

/**
 * Raise the fixed alert, never a file: macOS goes through the host helper's
 * fixed `/usr/bin/afplay` system sound, Linux rings the terminal bell.
 *
 * @typedef {object} SystemAlertOptions
 * @property {NodeJS.Platform} [platform] Platform override for tests.
 * @property {Record<string, string | undefined>} [env] Environment source.
 * @property {NodeJS.WritableStream} [stdout] Terminal for the Linux bell.
 * @property {(path: string) => any} [connect] Transport override for tests.
 * @property {(run: () => void, ms: number) => unknown} [schedule] Clock override.
 * @property {(handle: unknown) => void} [cancel] Clock override.
 * @property {(message: string) => void} [log] Diagnostic trace sink.
 * @returns {Promise<{ ok: boolean, message: string }>}
 */
export function playSystemAlert(options = {}) {
  const platform = options.platform || process.platform;
  if (platform === "linux") {
    return Promise.resolve(ringBell(options));
  }
  if (platform !== "darwin") {
    return Promise.resolve(unavailable("this platform has no host-side alert helper"));
  }
  return requestAlert(options);
}

/**
 * Turn a `playSystemAlert` outcome into the `sound_play` tool result.
 *
 * @param {{ ok: boolean, message: string }} result
 * @returns {{ content: { type: string, text: string }[], isError: boolean }}
 */
export function systemAlertToolResult(result) {
  return {
    content: [{ type: "text", text: result.message }],
    isError: result.ok !== true,
  };
}

/** @param {SystemAlertOptions} options */
function ringBell(options) {
  const stdout = options.stdout || process.stdout;
  if (!stdout || !stdout.isTTY || stdout.writable === false) {
    return unavailable("the Linux alert is the terminal bell, and this session has no interactive terminal");
  }
  stdout.write(SYSTEM_ALERT_BELL);
  return { ok: true, message: RUNG };
}

/** @param {SystemAlertOptions} options */
function requestAlert(options) {
  const log = options.log || (() => {});
  const env = options.env || process.env;
  const schedule = options.schedule || ((run, ms) => setTimeout(run, ms));
  const cancel = options.cancel || ((handle) => clearTimeout(handle));
  const connect = options.connect || ((path) => netConnect({ path }));
  const socketPath = env[SOUND_ALERT_SOCKET_VAR] || "";
  const token = env[SOUND_ALERT_TOKEN_VAR] || "";

  if (!socketPath || !token) {
    log(SYSTEM_ALERT_NO_HELPER);
    return Promise.resolve(unavailable(SYSTEM_ALERT_NO_HELPER));
  }

  return new Promise((resolve) => {
    let settled = false;
    let timer = null;
    let socket = null;
    let answer = "";

    const finish = (result) => {
      if (settled) return;
      settled = true;
      if (timer !== null) {
        cancel(timer);
        timer = null;
      }
      if (socket) {
        try {
          socket.destroy();
        } catch {}
      }
      if (!result.ok) log("system alert request failed: " + result.message);
      resolve(result);
    };

    timer = schedule(
      () => finish(unavailable("the alert helper did not answer within " + duration(SOUND_ALERT_TIMEOUT_MS))),
      SOUND_ALERT_TIMEOUT_MS,
    );

    try {
      socket = connect(socketPath);
    } catch (error) {
      finish(unavailable("could not reach the alert helper: " + describe(error)));
      return;
    }

    socket.setEncoding("utf8");
    socket.on("connect", () => {
      socket.write(JSON.stringify({ token }) + "\n");
    });
    socket.on("data", (chunk) => {
      answer += String(chunk);
      if (answer.length > SOUND_ALERT_RESPONSE_LIMIT) {
        finish(unavailable("the alert helper's answer was larger than " + SOUND_ALERT_RESPONSE_LIMIT + " bytes"));
        return;
      }
      const newline = answer.indexOf("\n");
      if (newline < 0) return;
      let parsed;
      try {
        parsed = JSON.parse(answer.slice(0, newline));
      } catch {
        finish(unavailable("the alert helper's answer is not JSON"));
        return;
      }
      if (parsed && parsed.ok === true) {
        finish({ ok: true, message: ACCEPTED });
        return;
      }
      const reason = String((parsed && parsed.error) || "no reason given").slice(0, 200);
      finish(unavailable("the alert helper refused the request: " + reason));
    });
    socket.on("error", (error) => {
      finish(unavailable("could not reach the alert helper: " + describe(error)));
    });
    socket.on("close", () => {
      finish(unavailable("the alert helper closed the connection without answering"));
    });
  });
}

/** @param {string} reason */
function unavailable(reason) {
  return { ok: false, message: "system-ping is unavailable: " + reason };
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
