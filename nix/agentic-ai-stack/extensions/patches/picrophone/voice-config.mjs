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
