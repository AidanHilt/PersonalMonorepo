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
 * The phrase lists a caller hands in, with every non-string and blank entry
 * dropped.
 * @param {unknown} value
 * @returns {string[]}
 */
function normalizePhrases(value) {
  if (!Array.isArray(value)) return ACK_PHRASES.slice();
  return value.filter((phrase) => typeof phrase === "string" && phrase.trim());
}

/**
 * @param {AcknowledgmentOptions} [options]
 */
export function createAcknowledgment(options = {}) {
  let phrases = normalizePhrases(options.phrases);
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
      const pool = phrases;
      if (!pool.length) return;
      const drawn = Number(random());
      const at = Number.isFinite(drawn) ? Math.floor(drawn * pool.length) : 0;
      const index = Math.max(0, Math.min(pool.length - 1, at));
      log("acknowledging the wait");
      acknowledge(pool[index]);
    }, delayMs);
  }

  /**
   * Replace the pool a pending acknowledgment draws from, because the message
   * being answered is now a different one. The timer keeps running, and an
   * acknowledgment that already fired or was cancelled is left alone, so a
   * late message starts no second one.
   * @param {unknown} next
   */
  function notice(next) {
    if (settled || !Array.isArray(next)) return;
    phrases = normalizePhrases(next);
  }

  return { start, cancel, notice };
}
