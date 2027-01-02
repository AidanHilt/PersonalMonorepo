import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { test } from "node:test";

import {
  SOUND_ALERT_RESPONSE_LIMIT,
  SOUND_ALERT_SOCKET_VAR,
  SOUND_ALERT_TIMEOUT_MS,
  SOUND_ALERT_TOKEN_VAR,
  SYSTEM_ALERT_BELL,
  SYSTEM_ALERT_FILE,
  SYSTEM_ALERT_NO_HELPER,
  playSystemAlert,
  systemAlertToolResult,
} from "./system-alert.mjs";

const TOKEN = "0f1e2d3c";
const SOCKET = "/tmp/pi-sound-abc/alert.sock";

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
    destroyed: false,
    on(event, listener) {
      emitter.on(event, listener);
      return socket;
    },
    setEncoding() {},
    write(text) {
      socket.written.push(text);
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

function fakeStdout(isTTY) {
  const writes = [];
  return {
    isTTY,
    writable: true,
    writes,
    write(text) {
      writes.push(text);
    },
  };
}

function harness(options = {}) {
  const clock = fakeClock();
  const socket = fakeSocket();
  const connects = [];
  const logs = [];
  const settled = playSystemAlert({
    platform: options.platform || "darwin",
    env: options.env || {},
    stdout: options.stdout,
    log: (message) => logs.push(message),
    connect: (path) => {
      connects.push(path);
      if (options.connectThrows) throw new Error("no such socket");
      return socket;
    },
    schedule: (run, ms) => clock.schedule(run, ms),
    cancel: (timer) => clock.cancel(timer),
  });
  return { settled, socket, clock, connects, logs };
}

const enabled = {
  [SOUND_ALERT_SOCKET_VAR]: SOCKET,
  [SOUND_ALERT_TOKEN_VAR]: TOKEN,
};

test("the fixed alert is the one reserved file name", () => {
  assert.equal(SYSTEM_ALERT_FILE, "system-ping");
  assert.equal(SYSTEM_ALERT_BELL, "\u0007");
});

test("without the helper the request reports it and connects to nothing", async () => {
  const { settled, connects, logs, clock } = harness({ env: {} });
  assert.deepEqual(connects, []);

  const result = await settled;
  assert.equal(result.ok, false);
  assert.match(result.message, /unavailable/);
  assert.match(logs[0], /no host-side alert helper/);
  assert.equal(clock.pending.length, 0, "nothing is left waiting");
});

test("exactly one token-authenticated request travels, naming no file", async () => {
  const { settled, socket } = harness({ env: enabled });

  socket.emit("connect");
  assert.equal(socket.written.length, 1);
  assert.ok(socket.written[0].endsWith("\n"), "the request is newline-terminated");
  const request = JSON.parse(socket.written[0]);
  assert.deepEqual(Object.keys(request), ["token"]);
  assert.equal(request.token, TOKEN);
  assert.equal(socket.written[0].includes(".aiff"), false, "the request names no sound file");

  socket.emit("data", '{"ok":true}\n');
  const result = await settled;
  assert.equal(result.ok, true);
  assert.match(result.message, /nothing about whether it was audible/);
  assert.equal(socket.destroyed, true, "the request socket is released");
});

test("an accepted alert drops its timeout", async () => {
  const { settled, socket, clock } = harness({ env: enabled });
  socket.emit("connect");
  socket.emit("data", '{"ok":true}\n');
  await settled;
  assert.deepEqual(clock.pending, []);
});

test("a refusal, a malformed answer and an oversized answer each report one reason", async () => {
  const refused = harness({ env: enabled });
  refused.socket.emit("connect");
  refused.socket.emit("data", '{"ok":false,"error":"invalid session token"}\n');
  const refusal = await refused.settled;
  assert.equal(refusal.ok, false);
  assert.match(refusal.message, /refused the request: invalid session token/);

  const malformed = harness({ env: enabled });
  malformed.socket.emit("connect");
  malformed.socket.emit("data", "not json\n");
  assert.match((await malformed.settled).message, /not JSON/);

  const huge = harness({ env: enabled });
  huge.socket.emit("connect");
  huge.socket.emit("data", "x".repeat(SOUND_ALERT_RESPONSE_LIMIT + 1));
  assert.match((await huge.settled).message, /larger than/);
});

test("a socket error, a bare close and a timeout each report once", async () => {
  const failed = harness({ env: enabled });
  failed.socket.emit("error", new Error("connect ENOENT"));
  assert.match((await failed.settled).message, /could not reach the alert helper: connect ENOENT/);

  const closed = harness({ env: enabled });
  closed.socket.emit("close");
  assert.match((await closed.settled).message, /without answering/);

  const timedOut = harness({ env: enabled });
  assert.equal(timedOut.clock.pending[0].ms, SOUND_ALERT_TIMEOUT_MS);
  timedOut.clock.fire();
  assert.match((await timedOut.settled).message, /did not answer within 10s/);
});

test("a transport that cannot be created is reported, not thrown", async () => {
  const { settled } = harness({ env: enabled, connectThrows: true });
  assert.match((await settled).message, /could not reach the alert helper/);
});

test("Linux rings the bell only on an interactive terminal", async () => {
  const tty = fakeStdout(true);
  const rung = await playSystemAlert({ platform: "linux", stdout: tty });
  assert.equal(rung.ok, true);
  assert.deepEqual(tty.writes, [SYSTEM_ALERT_BELL]);

  const piped = fakeStdout(false);
  const unavailable = await playSystemAlert({ platform: "linux", stdout: piped });
  assert.equal(unavailable.ok, false);
  assert.match(unavailable.message, /no interactive terminal/);
  assert.deepEqual(piped.writes, []);
});

test("an unsupported platform reports unavailable without any fallback", async () => {
  const { settled, connects } = harness({ platform: "win32", env: enabled });
  const result = await settled;
  assert.equal(result.ok, false);
  assert.match(result.message, /no host-side alert helper/);
  assert.deepEqual(connects, [], "no socket is dialled on an unsupported platform");
});

test("the tool result carries the message and the failure flag", () => {
  assert.deepEqual(systemAlertToolResult({ ok: true, message: "accepted" }), {
    content: [{ type: "text", text: "accepted" }],
    isError: false,
  });
  assert.deepEqual(systemAlertToolResult({ ok: false, message: SYSTEM_ALERT_NO_HELPER }), {
    content: [{ type: "text", text: SYSTEM_ALERT_NO_HELPER }],
    isError: true,
  });
});
