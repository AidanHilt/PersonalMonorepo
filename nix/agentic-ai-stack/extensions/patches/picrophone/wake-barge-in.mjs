import { detectWake } from "./wake-phrases.mjs";

/**
 * A wake phrase said while our own playback is running is a barge-in: the
 * playback stops on the partial transcript, and the utterance that phrase
 * opened keeps going, so its final transcript still carries the request.
 *
 * @param {{ detect?: (text: unknown, phrases: string[], mode: "start" | "anywhere") => { heard: boolean, rest: string } }} [options]
 */
export function createWakeBargeIn(options = {}) {
  const detect = typeof options.detect === "function" ? options.detect : detectWake;
  let pending = false;

  return {
    /**
     * Whether this partial transcript interrupts our playback, which arms the
     * utterance for its final. Only the first partial of an utterance does, so
     * the repeated transcripts of one phrase never interrupt twice.
     * @param {unknown} text
     * @param {string[]} phrases
     * @returns {boolean}
     */
    partial(text, phrases) {
      if (pending) return false;
      if (!detect(text, phrases, "anywhere").heard) return false;
      pending = true;
      return true;
    },

    /**
     * What the final transcript of this utterance asks for, dropping the
     * pending phrase either way. The phrase is read from the final when the
     * final still carries it, and the whole transcript is the request when the
     * partial already consumed it.
     * @param {unknown} text
     * @param {string[]} phrases
     * @returns {{ action: "submit" | "stop" | "ignore", request: string }}
     */
    final(text, phrases) {
      const wasPending = pending;
      pending = false;
      const wake = detect(text, phrases, "anywhere");
      if (wake.heard) {
        if (!wake.rest) return { action: "stop", request: "" };
        return { action: "submit", request: wake.rest };
      }
      const spoken = typeof text === "string" ? text.trim() : "";
      if (wasPending && spoken) return { action: "submit", request: spoken };
      return { action: "ignore", request: "" };
    },

    /** Drop a phrase left over from an utterance that never finished. */
    clear() {
      pending = false;
    },

    /** Whether a phrase is waiting for its final transcript. */
    isPending() {
      return pending;
    },
  };
}
