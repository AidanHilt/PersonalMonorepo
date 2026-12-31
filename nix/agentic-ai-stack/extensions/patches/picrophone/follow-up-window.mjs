
/** How long spoken input needs no wake phrase after a reply, in ms. */
export const FOLLOW_UP_WINDOW_MS = 60000;

/**
 * @typedef {object} FollowUpWindowOptions
 * @property {number} [windowMs] How long the window stays open.
 * @property {() => number} [now] Clock override for tests.
 * @property {(run: () => void, ms: number) => unknown} [schedule] Clock override for tests.
 * @property {(timer: unknown) => void} [clear] Clock override for tests.
 * @property {(message: string) => void} [log] Diagnostic trace sink.
 */

/**
 * @param {FollowUpWindowOptions} [options]
 */
export function createFollowUpWindow(options = {}) {
  const windowMs = Number.isFinite(options.windowMs) ? options.windowMs : FOLLOW_UP_WINDOW_MS;
  const now = typeof options.now === "function" ? options.now : () => Date.now();
  const schedule = options.schedule || ((run, ms) => setTimeout(run, ms));
  const clear = options.clear || ((timer) => clearTimeout(timer));
  const log = typeof options.log === "function" ? options.log : () => {};

  let timer = null;
  let expiresAt = 0;
  let generation = 0;

  /**
   * Close the window. A closed window stays closed: a stale expiry callback
   * is ignored rather than reported.
   * @param {string} reason
   */
  function close(reason) {
    const wasOpen = timer !== null;
    generation += 1;
    if (timer !== null) {
      clear(timer);
      timer = null;
    }
    expiresAt = 0;
    if (wasOpen) log("follow-up window closed (" + (reason || "no reason given") + ")");
  }

  /** Open the window, restarting the minute if it was already open. */
  function arm() {
    if (timer !== null) clear(timer);
    generation += 1;
    const token = generation;
    expiresAt = now() + windowMs;
    timer = schedule(() => {
      if (token !== generation) return;
      timer = null;
      expiresAt = 0;
      log("follow-up window expired");
    }, windowMs);
    log("follow-up window open for " + windowMs + "ms");
  }

  /** Whether ordinary speech is a request right now. */
  function isOpen() {
    return timer !== null && now() < expiresAt;
  }

  return { arm, close, isOpen };
}
