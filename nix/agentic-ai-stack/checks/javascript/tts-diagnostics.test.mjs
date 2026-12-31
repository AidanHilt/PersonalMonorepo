import assert from "node:assert/strict";
import { test } from "node:test";

import {
  REDACTED_TEXT,
  TTS_STDERR_LIMIT,
  createStderrBuffer,
  createTtsRun,
  redactSpokenText,
} from "./tts-diagnostics.mjs";

const SPOKEN = "the deployment finished at noon";

function fakeChild() {
  const listeners = [];
  return {
    stderr: {
      on(event, listener) {
        listeners.push(listener);
      },
    },
    stderrData(text) {
      for (const listener of listeners) listener(text);
    },
  };
}

function harness(options = {}) {
  const warnings = [];
  const logs = [];
  const run = createTtsRun({
    warn: (message) => warnings.push(message),
    log: (message) => logs.push(message),
    engine: options.engine,
    timeoutMs: options.timeoutMs,
    redact: options.redact === undefined ? redactSpokenText(SPOKEN) : options.redact,
  });
  const child = fakeChild();
  run.track(child);
  return { run, child, warnings, logs };
}

test("a normal exit reports nothing, stderr or not", () => {
  const quiet = harness();
  quiet.run.exited(0, null);
  assert.deepEqual(quiet.warnings, []);

  const noisy = harness();
  noisy.child.stderrData("warning: voice data missing\n");
  noisy.run.exited(0, null);
  assert.deepEqual(noisy.warnings, [], "stderr alone is not a failure");
});

test("a nonzero exit quotes the engine, the status and the stderr tail", () => {
  const { run, child, warnings } = harness({ engine: "av" });
  child.stderrData("error: " + SPOKEN + " (AVSpeech: no voice installed)");
  run.exited(1, null);

  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /^picrophone tts \(av\) exited with status 1: /);
  assert.match(warnings[0], /no voice installed/);
  assert.ok(warnings[0].includes(REDACTED_TEXT), "the spoken text is scrubbed");
  assert.equal(warnings[0].includes(SPOKEN), false, "the spoken text never reaches the warning");
});

test("a nonzero exit without stderr still reports the status", () => {
  const { run, warnings } = harness({ engine: "say" });
  run.exited(2, null);
  assert.deepEqual(warnings, ["picrophone tts (say) exited with status 2"]);
});

test("an unspecified engine is reported as auto", () => {
  const { run, warnings } = harness();
  run.exited(1, null);
  assert.match(warnings[0], /^picrophone tts \(auto\) exited with status 1$/);
});

test("a spawn failure reports its reason", () => {
  const { run, warnings, logs } = harness({ engine: "av" });
  run.spawnFailed(new Error("spawn /nix/store/x/bin/picrophone ENOENT"));

  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /^picrophone tts \(av\) could not start: spawn .* ENOENT$/);
  assert.deepEqual(logs, warnings, "the trace keeps the reported warning, not the text");
});

test("an intentional stop stays silent", () => {
  const { run, child, warnings } = harness();
  child.stderrData("terminated\n");
  run.stopped();
  run.exited(null, "SIGTERM");
  assert.deepEqual(warnings, [], "barge-in and voice-off are not failures");
});

test("an unexpected signal is reported", () => {
  const { run, warnings } = harness({ engine: "av" });
  run.exited(null, "SIGSEGV");
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /was killed by SIGSEGV/);
});

test("a close without a status is reported", () => {
  const { run, warnings } = harness();
  run.exited(null, null);
  assert.match(warnings[0], /exited without a status/);
});

test("a timeout reports once and the kill it triggers stays silent", () => {
  const { run, warnings } = harness({ timeoutMs: 15000 });
  run.timedOut();
  run.exited(null, "SIGKILL");
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /produced no completion within 15s/);
});

test("a timeout quotes its own bound", () => {
  const { run, warnings } = harness({ timeoutMs: 14500 });
  run.timedOut();
  assert.match(warnings[0], /within 14500ms/);
});

test("one playback reports at most one warning", () => {
  const { run, child, warnings } = harness();
  child.stderrData("boom\n");
  run.exited(1, null);
  run.exited(1, null);
  run.timedOut();
  run.spawnFailed(new Error("late"));
  run.stopped();
  run.exited(null, "SIGKILL");
  assert.equal(warnings.length, 1);
});

test("the stderr buffer keeps only its tail, bounded and on one line", () => {
  const bounded = createStderrBuffer(10);
  bounded.push("1234567890abc");
  assert.equal(bounded.excerpt(), "…4567890abc");

  const flat = createStderrBuffer();
  flat.push("  first\n\n\tsecond  ");
  assert.equal(flat.excerpt(), "first second");

  const huge = createStderrBuffer();
  huge.push("x".repeat(TTS_STDERR_LIMIT));
  huge.push("error: " + SPOKEN);
  assert.ok(huge.excerpt().length <= 401, "the excerpt stays notification-sized");
  assert.ok(huge.excerpt().startsWith("…"), "the dropped head is marked");
});

test("the scrubber hides the spoken text and its lines", () => {
  const redact = redactSpokenText("first line of speech\nsecond line of speech");
  assert.equal(redact("heard: first line of speech"), "heard: " + REDACTED_TEXT);
  assert.equal(redact("first line of speech second line of speech"), REDACTED_TEXT);
  assert.equal(redact("something else entirely"), "something else entirely");
  assert.equal(redactSpokenText("ok")("smoke ok"), "smoke ok", "two letters are not a needle");
});

test("a scrubber given no text leaves stderr alone", () => {
  const { child, warnings, run } = harness({ redact: redactSpokenText("") });
  child.stderrData("error: nothing to speak");
  run.exited(1, null);
  assert.deepEqual(warnings, ["picrophone tts (auto) exited with status 1: error: nothing to speak"]);
});
