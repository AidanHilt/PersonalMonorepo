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
