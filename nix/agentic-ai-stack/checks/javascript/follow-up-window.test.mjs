import assert from "node:assert/strict";
import { test } from "node:test";

import { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./follow-up-window.mjs";

function fakeClock() {
  const timers = [];
  let time = 0;
  return {
    now: () => time,
    schedule(run, ms) {
      const timer = { run, ms, due: time + ms, cancelled: false };
      timers.push(timer);
      return timer;
    },
    clear(timer) {
      timer.cancelled = true;
    },
    get pending() {
      return timers.filter((timer) => !timer.cancelled);
    },
    advance(ms) {
      time += ms;
      for (const timer of this.pending) {
        if (timer.due > time) continue;
        timer.cancelled = true;
        timer.run();
      }
    },
  };
}

function harness(options = {}) {
  const clock = fakeClock();
  const logs = [];
  const window = createFollowUpWindow({
    ...options,
    now: () => clock.now(),
    schedule: (run, ms) => clock.schedule(run, ms),
    clear: (timer) => clock.clear(timer),
    log: (message) => logs.push(message),
  });
  return { window, clock, logs };
}

test("a session starts with no follow-up window", () => {
  const { window, clock, logs } = harness();
  assert.equal(FOLLOW_UP_WINDOW_MS, 60000);
  assert.equal(window.isOpen(), false);
  assert.deepEqual(clock.pending, []);
  assert.deepEqual(logs, []);
});

test("a reply opens it for exactly one minute", () => {
  const { window, clock } = harness();
  window.arm();
  assert.equal(clock.pending.length, 1);
  assert.equal(clock.pending[0].ms, 60000, "the window lasts one minute");
  assert.equal(window.isOpen(), true);
  clock.advance(FOLLOW_UP_WINDOW_MS - 1);
  assert.equal(window.isOpen(), true, "the last millisecond is still inside");
  clock.advance(1);
  assert.equal(window.isOpen(), false, "the minute is over");
  assert.deepEqual(clock.pending, [], "the expiry is not left pending");
});

test("each completed reply restarts the minute", () => {
  const { window, clock, logs } = harness();
  window.arm();
  clock.advance(30000);
  window.arm();
  assert.equal(clock.pending.length, 1, "the earlier expiry is dropped, not stacked");
  clock.advance(30000);
  assert.equal(window.isOpen(), true, "the second reply restarted the minute");
  clock.advance(30000);
  assert.equal(window.isOpen(), false);
  assert.equal(logs.filter((line) => line.includes("open for")).length, 2);
});

test("a barge-in closes it and takes the pending expiry with it", () => {
  const { window, clock, logs } = harness();
  window.arm();
  window.close("speech was interrupted");
  assert.equal(window.isOpen(), false);
  assert.deepEqual(clock.pending, []);
  clock.advance(FOLLOW_UP_WINDOW_MS);
  assert.equal(window.isOpen(), false, "it never reopens itself");
  assert.match(logs[1], /closed \(speech was interrupted\)/);
});

test("leaving voice mode closes it", () => {
  const { window, clock, logs } = harness();
  window.arm();
  window.close("voice mode stopped");
  assert.equal(window.isOpen(), false);
  clock.advance(FOLLOW_UP_WINDOW_MS);
  assert.equal(window.isOpen(), false);
  assert.equal(logs.filter((line) => line.includes("closed")).length, 1);
});

test("closing a window that was never opened is silent", () => {
  const { window, clock, logs } = harness();
  window.close("the next turn started");
  window.close("the next turn started");
  assert.deepEqual(logs, []);
  assert.deepEqual(clock.pending, []);
});

test("a hand-back re-arms the window a barge-in just closed", () => {
  const { window, clock, logs } = harness();
  window.arm();
  window.close("speech was interrupted");
  window.arm();
  assert.equal(window.isOpen(), true, "the interruption hands the turn back in follow-up mode");
  assert.equal(clock.pending.length, 1, "one timer, never stacked");
  assert.equal(clock.pending[0].ms, FOLLOW_UP_WINDOW_MS);
  assert.match(logs.join("\n"), /closed \(speech was interrupted\)[\s\S]*open for 60000ms/);
  clock.advance(FOLLOW_UP_WINDOW_MS);
  assert.equal(window.isOpen(), false, "the hand-back's minute expires on its own");
});

test("a stale expiry never touches the window that replaced it", () => {
  const { window, clock } = harness();
  window.arm();
  const first = clock.pending[0];
  window.arm();
  first.run();
  assert.equal(window.isOpen(), true, "the superseded expiry is ignored");
  window.close("speech was interrupted");
  first.run();
  assert.equal(window.isOpen(), false, "a closed window stays closed");
  window.arm();
  assert.equal(window.isOpen(), true, "a later reply opens a fresh window");
});

test("a configured window and an unusable one", () => {
  const short = harness({ windowMs: 500 });
  short.window.arm();
  assert.equal(short.clock.pending[0].ms, 500);
  short.clock.advance(500);
  assert.equal(short.window.isOpen(), false);

  const fallback = harness({ windowMs: Number.NaN });
  fallback.window.arm();
  assert.equal(fallback.clock.pending[0].ms, FOLLOW_UP_WINDOW_MS);
});
