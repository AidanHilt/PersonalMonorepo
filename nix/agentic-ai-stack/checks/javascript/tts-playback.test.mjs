import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { test } from "node:test";

import {
  TTS_PLAYBACK_NOT_ENABLED,
  TTS_PLAYBACK_RESPONSE_LIMIT,
  TTS_PLAYBACK_SOCKET_VAR,
  TTS_PLAYBACK_TOKEN_VAR,
  requestTtsPlayback,
} from "./tts-playback.mjs";

const SPOKEN = "the deployment finished at noon";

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

function harness(options = {}) {
  const clock = fakeClock();
  const socket = fakeSocket();
  const errors = [];
  const closes = [];
  const logs = [];
  const connects = [];
  const handle = requestTtsPlayback({
    text: options.text === undefined ? SPOKEN : options.text,
    engine: options.engine,
    voiceId: options.voiceId,
    rate: options.rate,
    env: options.env || {},
    log: (message) => logs.push(message),
    connect: (path) => {
      connects.push(path);
      if (options.connectThrows) throw new Error("no such socket");
      return socket;
    },
    schedule: (run, ms) => clock.schedule(run, ms),
  });
  handle.on("error", (error) => errors.push(error.message));
  handle.on("close", (code, signal) => closes.push({ code, signal }));
  return { handle, socket, clock, errors, closes, logs, connects };
}

const enabled = {
  [TTS_PLAYBACK_SOCKET_VAR]: "/tmp/pi-voice-abc/launch.sock",
  [TTS_PLAYBACK_TOKEN_VAR]: "0f1e2d3c",
};

function leaksText(value) {
  return String(value).includes(SPOKEN);
}

test("without the helper nothing is spoken and the warning says what to do", () => {
  const { handle, socket, clock, errors, logs, connects } = harness({ env: {} });

  handle.stdin.end();

  assert.deepEqual(connects, []);
  assert.deepEqual(errors, [], "the warning is delivered asynchronously");
  assert.equal(socket.written.length, 0, "nothing may be spoken without the helper");
  assert.equal(clock.pending.length, 1);

  clock.fire();

  assert.deepEqual(errors, [TTS_PLAYBACK_NOT_ENABLED]);
  assert.match(errors[0], /--voice/);
  assert.equal(leaksText(errors[0]), false);
  assert.equal(leaksText(logs.join("\n")), false);
});

test("one authenticated request carries the text and names no executable", () => {
  // The rate on the request is the configured factor of the engine's
  // own default: the host helper, not this sandbox, translates it into
  // the units picrophone's --rate takes.
  const { handle, socket, clock, errors, closes, logs } = harness({
    env: enabled,
    engine: "av",
    voiceId: "com.apple.voice.compact.en-US.Samantha",
    rate: 1.3,
  });

  assert.equal(socket.written.length, 0, "the request waits for the text");
  handle.stdin.end(SPOKEN);
  socket.emit("connect");

  assert.equal(socket.written.length, 1);
  assert.ok(socket.written[0].endsWith("\n"), "the request is newline-terminated");
  const request = JSON.parse(socket.written[0]);
  assert.deepEqual(Object.keys(request).sort(), ["token", "tts"]);
  assert.equal(request.token, enabled[TTS_PLAYBACK_TOKEN_VAR]);
  assert.deepEqual(request.tts, {
    text: SPOKEN,
    engine: "av",
    voice: "com.apple.voice.compact.en-US.Samantha",
    rate: 1.3,
  });
  assert.equal(socket.written[0].includes("picrophone"), false, "the request names no executable");
  assert.equal(socket.written[0].includes("Picrophone.app"), false, "the request names no app");
  assert.equal(leaksText(logs.join("\n")), false, "the trace keeps no part of the text");
  assert.equal(clock.pending.length, 0, "a started playback schedules nothing");

  socket.emit("data", '{"ok":true}\n');

  assert.deepEqual(errors, []);
  assert.deepEqual(closes, [{ code: 0, signal: null }]);
  assert.equal(socket.destroyed, true, "the request socket is released");
});

test("an unset engine, voice and rate are left out of the request", () => {
  const { handle, socket } = harness({ env: enabled });
  handle.stdin.end(SPOKEN);
  socket.emit("connect");
  assert.deepEqual(Object.keys(JSON.parse(socket.written[0]).tts), ["text"]);
});

test("a rate the configuration did not resolve is not sent as a number", () => {
  for (const rate of [undefined, Number.NaN, Infinity]) {
    const { handle, socket } = harness({ env: enabled, rate });
    handle.stdin.end(SPOKEN);
    socket.emit("connect");
    assert.deepEqual(
      Object.keys(JSON.parse(socket.written[0]).tts),
      ["text"],
      "rate " + String(rate) + " must not travel",
    );
  }
});

test("the close reports a finished playback, not an accepted request", () => {
  const { handle, socket, closes } = harness({ env: enabled });
  handle.stdin.end(SPOKEN);
  socket.emit("connect");
  socket.emit("data", '{"ok"');
  assert.deepEqual(closes, [], "a partial answer settles nothing");
});

test("a refusal quotes the helper's bounded reason and never the text", () => {
  const { handle, socket, clock, errors, closes, logs } = harness({ env: enabled, engine: "say" });
  handle.stdin.end(SPOKEN);
  socket.emit("connect");
  socket.emit("data", '{"ok":false,"error":"the tts text is 0 bytes, at most 32768 are allowed"}\n');
  clock.fire();

  assert.deepEqual(closes, []);
  assert.equal(errors.length, 1);
  assert.match(errors[0], /refused the playback/);
  assert.match(errors[0], /at most 32768/);
  assert.equal(leaksText(errors[0]), false);
  assert.equal(leaksText(logs.join("\n")), false);
});

test("an answer without a reason still reports the refusal", () => {
  const { handle, socket, clock, errors } = harness({ env: enabled });
  handle.stdin.end(SPOKEN);
  socket.emit("connect");
  socket.emit("data", '{"ok":false}\n');
  clock.fire();
  assert.match(errors[0], /no reason given/);
});

test("an oversized or unparseable answer is refused", () => {
  const huge = harness({ env: enabled });
  huge.handle.stdin.end(SPOKEN);
  huge.socket.emit("connect");
  huge.socket.emit("data", "x".repeat(TTS_PLAYBACK_RESPONSE_LIMIT + 1));
  huge.clock.fire();
  assert.equal(huge.errors.length, 1);
  assert.match(huge.errors[0], /larger than/);

  const malformed = harness({ env: enabled });
  malformed.handle.stdin.end(SPOKEN);
  malformed.socket.emit("connect");
  malformed.socket.emit("data", "not json\n");
  malformed.clock.fire();
  assert.match(malformed.errors[0], /not JSON/);
});

test("a socket error, a bare close and a transport failure are reported", () => {
  const failed = harness({ env: enabled });
  failed.handle.stdin.end(SPOKEN);
  failed.socket.emit("connect");
  failed.socket.emit("error", new Error("connect ENOENT"));
  failed.clock.fire();
  assert.equal(failed.errors.length, 1);
  assert.match(failed.errors[0], /could not reach the voice helper/);
  assert.match(failed.errors[0], /connect ENOENT/);

  const closed = harness({ env: enabled });
  closed.handle.stdin.end(SPOKEN);
  closed.socket.emit("close");
  closed.clock.fire();
  assert.match(closed.errors[0], /closed the connection before the playback finished/);

  const transport = harness({ env: enabled, connectThrows: true });
  transport.handle.stdin.end(SPOKEN);
  transport.clock.fire();
  assert.match(transport.errors[0], /could not reach the voice helper: no such socket/);
});

test("kill stops the playback and settles the run once", () => {
  const { handle, socket, errors, closes, logs } = harness({ env: enabled });
  handle.stdin.end(SPOKEN);
  socket.emit("connect");

  handle.kill("SIGTERM");

  assert.equal(socket.destroyed, true, "the helper sees the connection go away");
  assert.deepEqual(closes, [{ code: null, signal: "SIGTERM" }]);
  assert.deepEqual(errors, [], "a stop is not a failure");
  assert.equal(leaksText(logs.join("\n")), false);

  socket.emit("data", '{"ok":false,"error":"late"}\n');
  socket.emit("close");
  handle.kill("SIGKILL");

  assert.deepEqual(closes, [{ code: null, signal: "SIGTERM" }]);
  assert.deepEqual(errors, []);
});

test("nothing after the first outcome reports a second one", () => {
  const { handle, socket, clock, errors, closes } = harness({ env: enabled });
  handle.stdin.end(SPOKEN);
  socket.emit("connect");
  socket.emit("data", '{"ok":true}\n');

  socket.emit("data", '{"ok":false,"error":"late"}\n');
  socket.emit("error", new Error("late"));
  socket.emit("close");
  handle.kill("SIGTERM");
  clock.fire();

  assert.deepEqual(errors, []);
  assert.deepEqual(closes, [{ code: 0, signal: null }]);
});
