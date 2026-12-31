import assert from "node:assert/strict";
import { test } from "node:test";

import {
  DEFAULT_WAKE_PHRASES,
  MAX_WAKE_PHRASES,
  WAKE_PHRASE_MAX_CHARS,
  detectWake,
  normalizeWakePhrase,
  parseWakeArgument,
  resolveWakePhrases,
} from "./wake-phrases.mjs";

test("a session listens for jarvis until one is configured", () => {
  assert.deepEqual(DEFAULT_WAKE_PHRASES, ["jarvis"]);
  assert.deepEqual(resolveWakePhrases(undefined), ["jarvis"]);
  assert.deepEqual(resolveWakePhrases([]), ["jarvis"]);
  assert.deepEqual(resolveWakePhrases(["", "   "]), ["jarvis"]);
  assert.deepEqual(resolveWakePhrases("jarvis"), ["jarvis"], "a bare string is not a list");
  assert.deepEqual(resolveWakePhrases([42, null]), ["jarvis"]);
});

test("a phrase normalizes to lowercase single-spaced words", () => {
  assert.equal(normalizeWakePhrase("  Hey,   Jarvis!  "), "hey, jarvis");
  assert.equal(normalizeWakePhrase("...jarvis..."), "jarvis");
  assert.equal(normalizeWakePhrase(7), "");
});

test("a fresh utterance must open with the phrase, which is then dropped", () => {
  assert.deepEqual(detectWake("Jarvis, what's the weather", ["jarvis"], "start"), {
    heard: true,
    phrase: "jarvis",
    rest: "what's the weather",
  });
  assert.equal(detectWake("JARVIS open the pod bay doors", ["jarvis"]).rest, "open the pod bay doors");
  assert.equal(detectWake("jarvis!!!   turn on the lights", ["jarvis"]).rest, "turn on the lights");
  assert.equal(detectWake("jarvis", ["jarvis"]).rest, "", "the phrase alone is no request");
});

test("a sentence that merely mentions the phrase is not an utterance", () => {
  assert.equal(detectWake("hey jarvis turn on the lights", ["jarvis"], "start").heard, false);
  assert.equal(detectWake("could you ask jarvis about it", ["jarvis"], "start").heard, false);
  assert.equal(detectWake("jarvisonic sound", ["jarvis"], "start").heard, false);
  assert.equal(detectWake("nothing to hear here", ["jarvis"], "start").heard, false);
});

test("a transcript captured over our own audio may carry the phrase anywhere", () => {
  assert.deepEqual(detectWake("pop jarvis stop the music", ["jarvis"], "anywhere"), {
    heard: true,
    phrase: "jarvis",
    rest: "stop the music",
  });
  assert.equal(detectWake("jarvis what time is it", ["jarvis"], "anywhere").rest, "what time is it");
  assert.equal(detectWake("jarvisonic", ["jarvis"], "anywhere").heard, false);
  assert.equal(detectWake("nothing here", ["jarvis"], "anywhere").heard, false);
  // The echo limitation, stated as behaviour: a phrase buried in our own
  // speech leaves the words after it as the utterance.
  assert.equal(detectWake("the jarvis log is long", ["jarvis"], "anywhere").rest, "log is long");
});

test("every phrase the session listens for is tried, earliest match first", () => {
  assert.equal(detectWake("Computer, dim the lights", ["hey jarvis", "computer"]).rest, "dim the lights");
  assert.equal(detectWake("hey jarvis dim the lights", ["hey jarvis", "computer"]).rest, "dim the lights");
  assert.deepEqual(
    detectWake("jarvis dim the lights", ["lights", "jarvis"], "anywhere"),
    { heard: true, phrase: "jarvis", rest: "dim the lights" },
  );
});

test("a phrase list is de-duplicated, bounded and never empty", () => {
  assert.deepEqual(resolveWakePhrases(["jarvis", "Jarvis", "JARVIS"]), ["jarvis"]);
  assert.equal(resolveWakePhrases(["a", "b", "c", "d", "e"]).length, MAX_WAKE_PHRASES);
  assert.deepEqual(resolveWakePhrases(["x".repeat(WAKE_PHRASE_MAX_CHARS + 1)]), ["jarvis"]);
  assert.deepEqual(resolveWakePhrases(["x".repeat(WAKE_PHRASE_MAX_CHARS)]), ["x".repeat(WAKE_PHRASE_MAX_CHARS)]);
});

test("/wake parses one or more phrases", () => {
  assert.deepEqual(parseWakeArgument("hey jarvis"), { ok: true, phrases: ["hey jarvis"] });
  assert.deepEqual(parseWakeArgument("Hey Jarvis, computer"), {
    ok: true,
    phrases: ["hey jarvis", "computer"],
  });
  assert.deepEqual(parseWakeArgument("jarvis; jarvis"), { ok: true, phrases: ["jarvis"] });
  assert.equal(parseWakeArgument("").ok, false);
  assert.equal(parseWakeArgument(undefined).ok, false);
  assert.match(parseWakeArgument("jarvis, ").error, /may not be blank/);
  assert.match(parseWakeArgument("a,b,c,d,e").error, /at most/);
  assert.match(parseWakeArgument("x".repeat(WAKE_PHRASE_MAX_CHARS + 1)).error, /characters/);
});

test("an unusable transcript is never a request", () => {
  assert.deepEqual(detectWake(undefined, ["jarvis"]), { heard: false, phrase: "", rest: "" });
  assert.deepEqual(detectWake("jarvis go", []), { heard: false, phrase: "", rest: "" });
  assert.deepEqual(detectWake(42, ["jarvis"]), { heard: false, phrase: "", rest: "" });
});
