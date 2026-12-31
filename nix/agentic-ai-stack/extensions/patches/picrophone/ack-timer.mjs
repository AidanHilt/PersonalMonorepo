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
