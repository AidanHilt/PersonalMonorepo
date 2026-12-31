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
  // Escape everything a phrase could mean to a regex.
  const escaped = words.map((word) => word.replace(/[.*+?^$()|[\]{}\\]/g, "\\$&"));
  const body = escaped.join("[\\s,]+");
  const end = "(?![\\p{L}\\p{N}])";
  return mode === "anywhere"
    ? new RegExp("(?:^|[^\\p{L}\\p{N}]+)" + body + end, "iu")
    : new RegExp("^\\s*" + body + end, "iu");
}
