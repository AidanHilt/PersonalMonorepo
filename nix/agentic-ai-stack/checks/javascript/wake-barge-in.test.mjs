import assert from "node:assert/strict";
import { test } from "node:test";

import { createWakeBargeIn } from "./wake-barge-in.mjs";
import { DEFAULT_WAKE_PHRASES } from "./wake-phrases.mjs";

const jarvis = DEFAULT_WAKE_PHRASES;
const computer = ["hey computer", "computer"];

test("a phrase heard on a partial interrupts once and keeps the utterance", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("jarvis what's the", jarvis), true, "the phrase stops the playback");
  assert.equal(barge.isPending(), true, "the utterance is kept for its final");
  assert.equal(barge.partial("jarvis what's the time", jarvis), false, "a repeated partial never interrupts twice");
  assert.equal(barge.partial("jarvis what's the time now", jarvis), false);
  assert.deepEqual(barge.final("jarvis what's the time", jarvis), {
    action: "submit",
    request: "what's the time",
  });
  assert.equal(barge.isPending(), false, "the final consumes the phrase");
});

test("a request the partial already carried is submitted whole", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("jarvis what's the time", jarvis), true);
  assert.deepEqual(barge.final("what's the time", jarvis), {
    action: "submit",
    request: "what's the time",
  });
});

test("the phrase alone interrupts and submits nothing", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("jarvis", jarvis), true);
  assert.deepEqual(barge.final("jarvis", jarvis), { action: "stop", request: "" });
});

test("a phrase heard only on the final still asks for its request", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.isPending(), false);
  assert.deepEqual(barge.final("Jarvis, what's the time?", jarvis), {
    action: "submit",
    request: "what's the time?",
  });
  assert.deepEqual(barge.final("jarvis", jarvis), { action: "stop", request: "" });
});

test("the phrases a session configured are the ones heard", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("so hey computer could you", computer), true);
  assert.deepEqual(barge.final("hey computer play something", computer), {
    action: "submit",
    request: "play something",
  });

  const unheard = createWakeBargeIn();
  assert.equal(unheard.partial("jarvis play something", computer), false);
  assert.deepEqual(unheard.final("jarvis play something", computer), {
    action: "ignore",
    request: "",
  });
});

test("unrelated speech neither interrupts nor gets submitted", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("what's the", jarvis), false);
  assert.equal(barge.partial("what's the time", jarvis), false);
  assert.deepEqual(barge.final("what's the time", jarvis), { action: "ignore", request: "" });
});

test("a final with nothing after the phrase is no request mid-utterance either", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("jarvis what", jarvis), true);
  assert.deepEqual(barge.final("jarvis", jarvis), { action: "stop", request: "" });
});

test("an utterance that never finalizes leaves nothing behind", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("jarvis what's the", jarvis), true);
  barge.clear();
  assert.equal(barge.isPending(), false);
  assert.deepEqual(barge.final("what's the time", jarvis), { action: "ignore", request: "" });
  assert.equal(barge.partial("jarvis now", jarvis), true, "a later utterance barges in again");
});

test("the utterance after a barge-in needs its own phrase", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("jarvis what's the time", jarvis), true);
  assert.equal(barge.final("jarvis what's the time", jarvis).action, "submit");
  assert.equal(barge.partial("and then", jarvis), false);
  assert.deepEqual(barge.final("and then", jarvis), { action: "ignore", request: "" });
});

test("an empty final submits nothing", () => {
  const barge = createWakeBargeIn();
  assert.equal(barge.partial("jarvis", jarvis), true);
  assert.deepEqual(barge.final("   ", jarvis), { action: "ignore", request: "" });
  assert.equal(barge.isPending(), false);
});
