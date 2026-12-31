import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { test } from "node:test";

import {
  VOICE_LAUNCH_NOT_ENABLED,
  VOICE_LAUNCH_RESPONSE_LIMIT,
  VOICE_LAUNCH_SOCKET_VAR,
  VOICE_LAUNCH_TIMEOUT_MS,
  VOICE_LAUNCH_TOKEN_VAR,
  requestVoiceLaunch,
} from "./voice-launch.mjs";

const STT_SOCKET = "/tmp/picrophone/stt-4242-1700000000.sock";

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

function fakeSocket() {
  const emitter = new EventEmitter();
  const socket = {
    written: [],
    ended: false,
    destroyed: false,
    on(event, listener) {
      emitter.on(event, listener);
      return socket;
    },
    setEncoding() {},
    write(text) {
      socket.written.push(text);
    },
    end() {
      socket.ended = true;
    },
    destroy() {
      socket.destroyed = true;
    },
    emit(event, ...args) {
      emitter.emit(event, ...args);
    },
  };
  return socket;
}

function harness(options = {}) {
  const clock = fakeClock();
  const socket = fakeSocket();
  const errors = [];
  const closes = [];
  const logs = [];
  const connects = [];
  const launch = requestVoiceLaunch({
    env: options.env || {},
    argv: options.argv || ["stt", "--socket", STT_SOCKET, "--engine", "apple"],
    log: (message) => logs.push(message),
    connect: (path) => {
      connects.push(path);
      if (options.connectThrows) throw new Error("no such socket");
      return socket;
    },
    schedule: (run, ms) => clock.schedule(run, ms),
    cancel: (timer) => clock.cancel(timer),
  });
  launch.on("error", (error) => errors.push(error.message));
  launch.on("close", (code) => closes.push(code));
  return { launch, socket, clock, errors, closes, logs, connects };
}

const enabled = {
  [VOICE_LAUNCH_SOCKET_VAR]: "/tmp/pi-voice-abc/launch.sock",
  [VOICE_LAUNCH_TOKEN_VAR]: "0f1e2d3c",
};

test("without the helper it reports the actionable warning and connects to nothing", () => {
  const { socket, clock, errors, logs, connects } = harness({ env: {} });

  assert.deepEqual(connects, []);
  assert.deepEqual(errors, []);
  assert.deepEqual(logs, [VOICE_LAUNCH_NOT_ENABLED]);
  assert.equal(clock.pending.length, 1);
  assert.equal(clock.pending[0].ms, 0, "the warning is delivered asynchronously");

  clock.fire();

  assert.deepEqual(errors, [VOICE_LAUNCH_NOT_ENABLED]);
  assert.match(errors[0], /--voice/);
  assert.equal(socket.written.length, 0, "nothing may be launched without the helper");
});

test("exactly one token-authenticated request travels, with no executable or app", () => {
  const { socket, errors, closes } = harness({ env: enabled });

  socket.emit("connect");
  assert.equal(socket.written.length, 1);
  assert.ok(socket.written[0].endsWith("\n"), "the request is newline-terminated");
  const request = JSON.parse(socket.written[0]);
  assert.deepEqual(Object.keys(request).sort(), ["argv", "token"]);
  assert.equal(request.token, enabled[VOICE_LAUNCH_TOKEN_VAR]);
  assert.deepEqual(request.argv, ["stt", "--socket", STT_SOCKET, "--engine", "apple"]);
  assert.equal(socket.written[0].includes("open"), false, "the request names no executable");
  assert.equal(socket.written[0].includes("Picrophone.app"), false, "the request names no app");

  socket.emit("data", '{"ok":true}\n');

  assert.deepEqual(errors, []);
  assert.deepEqual(closes, [0]);
  assert.equal(socket.destroyed, true, "the request socket is released");
});

test("an accepted launch leaves the caller waiting for the app to dial back", () => {
  const { socket, clock, closes } = harness({ env: enabled });
  socket.emit("connect");
  socket.emit("data", '{"ok":true}\n');
  assert.deepEqual(closes, [0]);
  assert.deepEqual(clock.pending, [], "the request timeout is dropped once answered");
});

test("a refusal quotes the helper's bounded reason", () => {
  const { socket, errors, closes } = harness({ env: enabled });
  socket.emit("connect");
  socket.emit("data", '{"ok":false,"error":"invalid session token"}\n');

  assert.deepEqual(closes, []);
  assert.equal(errors.length, 1);
  assert.match(errors[0], /refused the launch/);
  assert.match(errors[0], /invalid session token/);
});

test("an answer without a reason still reports the refusal", () => {
  const { socket, errors } = harness({ env: enabled });
  socket.emit("connect");
  socket.emit("data", '{"ok":false}\n');
  assert.match(errors[0], /no reason given/);
});

test("a socket error, a bare close and a timeout each warn once", () => {
  const failed = harness({ env: enabled });
  failed.socket.emit("error", new Error("connect ENOENT"));
  assert.equal(failed.errors.length, 1);
  assert.match(failed.errors[0], /could not reach the voice launch helper/);
  assert.match(failed.errors[0], /connect ENOENT/);

  const closed = harness({ env: enabled });
  closed.socket.emit("close");
  assert.equal(closed.errors.length, 1);
  assert.match(closed.errors[0], /without answering/);

  const timedOut = harness({ env: enabled });
  assert.equal(timedOut.clock.pending[0].ms, VOICE_LAUNCH_TIMEOUT_MS);
  timedOut.clock.fire();
  assert.equal(timedOut.errors.length, 1);
  assert.match(timedOut.errors[0], /did not answer within 10s/);
});

test("an oversized, malformed or unparseable answer is refused", () => {
  const huge = harness({ env: enabled });
  huge.socket.emit("connect");
  huge.socket.emit("data", "x".repeat(VOICE_LAUNCH_RESPONSE_LIMIT + 1));
  assert.equal(huge.errors.length, 1);
  assert.match(huge.errors[0], /larger than/);

  const malformed = harness({ env: enabled });
  malformed.socket.emit("connect");
  malformed.socket.emit("data", "not json\n");
  assert.match(malformed.errors[0], /not JSON/);
});

test("a transport that cannot be created is reported, not thrown", () => {
  const { clock, errors } = harness({ env: enabled, connectThrows: true });
  assert.deepEqual(errors, []);
  assert.equal(clock.pending.length, 1, "the request timeout is dropped first");
  clock.fire();
  assert.equal(errors.length, 1);
  assert.match(errors[0], /could not reach the voice launch helper/);
});

test("nothing after the first outcome reports a second one", () => {
  const { socket, clock, errors, closes } = harness({ env: enabled });
  socket.emit("connect");
  socket.emit("data", '{"ok":true}\n');

  socket.emit("data", '{"ok":false,"error":"late"}\n');
  socket.emit("error", new Error("late"));
  socket.emit("close");
  clock.fire();

  assert.deepEqual(errors, []);
  assert.deepEqual(closes, [0]);
});
