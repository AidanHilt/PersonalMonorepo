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
