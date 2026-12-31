import assert from "node:assert/strict";
import { test } from "node:test";

import { ACK_DELAY_MS, ACK_PHRASES, createAcknowledgment } from "./ack-timer.mjs";

function fakeClock() {
  const timers = [];
  return {
    schedule(run, ms) {
      const timer = { run, ms, cancelled: false };
      timers.push(timer);
      return timer;
    },
    clear(timer) {
      timer.cancelled = true;
    },
    get pending() {
      return timers.filter((timer) => !timer.cancelled);
    },
    fire() {
      for (const timer of this.pending) {
        timer.cancelled = true;
        timer.run();
      }
    },
  };
}

function harness(options = {}) {
  const clock = fakeClock();
  const spoken = [];
  const logs = [];
  const ack = createAcknowledgment({
    phrases: options.phrases,
    delayMs: options.delayMs,
    random: options.random,
    acknowledge: (phrase) => spoken.push(phrase),
    log: (message) => logs.push(message),
    schedule: (run, ms) => clock.schedule(run, ms),
    clear: (timer) => clock.clear(timer),
  });
  return { ack, clock, spoken, logs };
}

test("a silent turn is acknowledged once, after two seconds", () => {
  const { ack, clock, spoken } = harness();
  assert.equal(ACK_DELAY_MS, 2000);
  ack.start();
  assert.equal(clock.pending.length, 1);
  assert.equal(clock.pending[0].ms, 2000, "the acknowledgment waits two seconds");
  assert.deepEqual(spoken, [], "nothing is said before the delay");
  clock.fire();
  assert.equal(spoken.length, 1);
  assert.ok(ACK_PHRASES.includes(spoken[0]), "a preprogrammed acknowledgment is spoken");
});

test("a reply that speaks first is its own acknowledgment", () => {
  const { ack, clock, spoken, logs } = harness();
  ack.start();
  ack.cancel("the reply started speaking");
  assert.deepEqual(clock.pending, [], "the timer is cleared, not left to fire");
  clock.fire();
  assert.deepEqual(spoken, []);
  assert.equal(logs.length, 1);
  assert.match(logs[0], /cancelled \(the reply started speaking\)/);
});

test("the turn ending before the delay cancels the acknowledgment", () => {
  const { ack, clock, spoken } = harness();
  ack.start();
  ack.cancel("the turn ended");
  clock.fire();
  assert.deepEqual(spoken, []);
  assert.deepEqual(clock.pending, []);
});

test("cancelling a fired acknowledgment is silent and changes nothing", () => {
  const { ack, clock, spoken, logs } = harness();
  ack.start();
  clock.fire();
  ack.cancel("late");
  assert.equal(spoken.length, 1);
  assert.equal(logs.filter((line) => line.includes("cancelled")).length, 0);
});

test("a fired acknowledgment never fires twice", () => {
  const { ack, clock, spoken } = harness();
  ack.start();
  clock.fire();
  ack.start();
  clock.fire();
  assert.equal(spoken.length, 1);
  assert.deepEqual(clock.pending, []);
});

test("starting twice schedules one acknowledgment", () => {
  const { ack, clock, spoken } = harness();
  ack.start();
  ack.start();
  assert.equal(clock.pending.length, 1);
  clock.fire();
  assert.equal(spoken.length, 1);
});

test("the pick is random, bounded and never undefined", () => {
  for (const [draw, want] of [
    [() => 0, ACK_PHRASES[0]],
    [() => 0.999, ACK_PHRASES[ACK_PHRASES.length - 1]],
    [() => 1, ACK_PHRASES[ACK_PHRASES.length - 1]],
    [() => Number.NaN, ACK_PHRASES[0]],
    [() => -1, ACK_PHRASES[0]],
  ]) {
    const { ack, clock, spoken } = harness({ random: draw });
    ack.start();
    clock.fire();
    assert.deepEqual(spoken, [want]);
  }
});

test("a session with no acknowledgment text says nothing", () => {
  const { ack, clock, spoken } = harness({ phrases: [] });
  ack.start();
  assert.deepEqual(clock.pending, []);
  clock.fire();
  assert.deepEqual(spoken, []);
});

test("an incoming message retargets the pool of a pending acknowledgment", () => {
  const { ack, clock, spoken } = harness({ phrases: ["first"], random: () => 0 });
  ack.start();
  ack.notice(["second", "third"]);
  assert.equal(clock.pending[0].ms, 2000, "retargeting does not restart the timer");
  clock.fire();
  assert.deepEqual(spoken, ["second"]);
});

test("a message after the acknowledgment spoke starts no second one", () => {
  const { ack, clock, spoken } = harness({ phrases: ["first"], random: () => 0 });
  ack.start();
  clock.fire();
  ack.notice(["late"]);
  ack.start();
  clock.fire();
  assert.deepEqual(spoken, ["first"]);
  assert.deepEqual(clock.pending, []);
});

test("a message after the turn cancelled the acknowledgment is silent", () => {
  const { ack, clock, spoken } = harness({ phrases: ["first"] });
  ack.start();
  ack.cancel("the reply started speaking");
  ack.notice(["late"]);
  clock.fire();
  assert.deepEqual(spoken, []);
});

test("a retargeted empty pool leaves the acknowledgment silent", () => {
  for (const next of [[], ["", "   "]]) {
    const { ack, clock, spoken } = harness({ phrases: ["first"] });
    ack.start();
    ack.notice(next);
    clock.fire();
    assert.deepEqual(spoken, [], "a pool of " + JSON.stringify(next) + " says nothing");
  }
});

test("a retarget that is not a phrase list is ignored", () => {
  for (const next of [null, undefined, "phrase"]) {
    const { ack, clock, spoken } = harness({ phrases: ["first"] });
    ack.start();
    ack.notice(next);
    clock.fire();
    assert.deepEqual(spoken, ["first"], "a notice of " + JSON.stringify(next) + " changes nothing");
  }
});
