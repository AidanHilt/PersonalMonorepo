import assert from "node:assert/strict";
import { test } from "node:test";

import {
  OPEN_CONNECT_TIMEOUT_MS,
  OPEN_STDERR_LIMIT,
  createOpenLaunch,
  createStderrBuffer,
  messageTypeName,
} from "./open-diagnostics.mjs";

function fakeChild() {
  const data = [];
  return {
    stderr: {
      on(event, listener) {
        data.push(listener);
      },
    },
    stderrData(text) {
      for (const listener of data) listener(text);
    },
  };
}

function fakeClock() {
  const timers = [];
  return {
    schedule(run, ms) {
      const timer = { run, ms, cancelled: false };
      timers.push(timer);
      return timer;
    },
    cancel(timer) {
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

function harness(overrides = {}) {
  const clock = fakeClock();
  const warnings = [];
  const logs = [];
  let cleans = 0;
  const launch = createOpenLaunch({
    ...overrides,
    onMessage: (message) => warnings.push(message.message),
    cleanup: () => {
      cleans += 1;
    },
    log: (message) => logs.push(message),
    schedule: (run, ms) => clock.schedule(run, ms),
    cancel: (timer) => clock.cancel(timer),
  });
  return { launch, clock, warnings, logs, child: fakeChild(), cleans: () => cleans };
}

test("a spawn error warns once, releases the socket and drops the timeout", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.track(child);

  launch.spawnFailed(Object.assign(new Error("voice launch helper is not configured"), { code: "ENOENT" }));

  assert.deepEqual(warnings, [
    "failed to launch Picrophone.app (could not start the launch: voice launch helper is not configured)",
  ]);
  assert.equal(cleans(), 1);
  assert.equal(clock.pending.length, 0, "a reported failure must cancel the timeout");
});

test("a non-zero open exit quotes its status and the bounded stderr tail", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.track(child);

  child.stderrData("LSApplicationCheckIn() failed");
  child.stderrData("LSOpenURLsWithRole() failed with error -10810 for Picrophone.app");
  launch.exited(1);

  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /open exited with status 1/);
  assert.match(warnings[0], /error -10810/);
  assert.equal(cleans(), 1);
  assert.equal(clock.pending.length, 0);
});

test("an open exit by signal is reported as such", () => {
  const { launch, warnings, child } = harness();
  launch.track(child);

  launch.exited(null, "SIGKILL");

  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /open was killed by SIGKILL/);
});

test("a zero open exit is expected: the app connects separately", () => {
  const { launch, warnings, child, cleans } = harness();
  launch.track(child);

  launch.exited(0);

  assert.deepEqual(warnings, []);
  assert.equal(cleans(), 0);
});

test("an app that never connects warns once after the timeout, then cleans up", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.track(child);

  assert.equal(clock.pending.length, 1);
  assert.equal(clock.pending[0].ms, OPEN_CONNECT_TIMEOUT_MS);
  clock.fire();

  assert.deepEqual(warnings, [
    "failed to launch Picrophone.app (nothing connected within 30s)",
  ]);
  assert.equal(cleans(), 1);
});

test("a late failure after the timeout warns and cleans up only once", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.track(child);
  launch.exited(0);
  clock.fire();

  child.stderrData("too late");
  launch.exited(1);

  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /nothing connected within 30s/);
  assert.equal(cleans(), 1);
});

test("a connection cancels the timeout and silences later events", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.track(child);

  launch.connected();
  assert.equal(clock.pending.length, 0, "connecting must cancel the timeout");

  launch.exited(0);
  launch.exited(1, null);
  launch.spawnFailed(new Error("late"));
  clock.fire();

  assert.deepEqual(warnings, []);
  assert.equal(cleans(), 0);
});

test("stopping the session silences every later event", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.track(child);

  launch.stopped();
  assert.equal(clock.pending.length, 0, "stopping must cancel the timeout");

  launch.exited(1);
  clock.fire();
  launch.spawnFailed(new Error("late"));

  assert.deepEqual(warnings, []);
  assert.equal(cleans(), 0);
});

test("a stop before the launch is tracked stays silent", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.stopped();

  launch.track(child);
  launch.exited(1);

  assert.deepEqual(warnings, []);
  assert.equal(clock.pending.length, 0);
  assert.equal(cleans(), 0);
});

test("a socket that cannot be created is reported as a bind failure", () => {
  const { launch, clock, warnings, child, cleans } = harness();
  launch.track(child);

  launch.listenFailed("listen EPERM: operation not permitted");

  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /could not create the voice socket/);
  assert.match(warnings[0], /EPERM/);
  assert.equal(cleans(), 1);
  assert.equal(clock.pending.length, 0);
});

test("the timeout is configurable and reads out in seconds or milliseconds", () => {
  const millis = harness({ timeoutMs: 2500 });
  millis.launch.track(millis.child);
  assert.equal(millis.clock.pending[0].ms, 2500);
  millis.clock.fire();
  assert.match(millis.warnings[0], /nothing connected within 2500ms/);

  const seconds = harness({ timeoutMs: 15000 });
  seconds.launch.track(seconds.child);
  seconds.clock.fire();
  assert.match(seconds.warnings[0], /nothing connected within 15s/);
});

test("the stderr buffer keeps only its tail, bounded and on one line", () => {
  const bounded = createStderrBuffer(10);
  bounded.push("1234567890abc");
  assert.equal(bounded.excerpt(), "…4567890abc");

  const flat = createStderrBuffer();
  flat.push("  first\n\n\tsecond  ");
  assert.equal(flat.excerpt(), "first second");

  const huge = createStderrBuffer();
  huge.push("x".repeat(OPEN_STDERR_LIMIT * 2));
  assert.ok(huge.excerpt().length <= 401, "the excerpt stays notification-sized");
});

test("only the message type survives logging", () => {
  assert.equal(messageTypeName({ type: "final", text: "a spoken secret" }), "final");
  assert.equal(messageTypeName({ type: "partial", text: "a spoken secret" }), "partial");
  assert.equal(messageTypeName("raw line"), "unknown");
  assert.equal(messageTypeName(null), "unknown");
});
