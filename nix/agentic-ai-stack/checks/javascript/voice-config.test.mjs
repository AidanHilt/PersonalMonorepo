import assert from "node:assert/strict";
import { test } from "node:test";

import {
  DEFAULT_TTS_RATE,
  DEFAULT_TTS_VOICE,
  TTS_RATE_MAX,
  TTS_RATE_MIN,
  describeVoiceSettings,
  normalizeRate,
  resolveVoiceSettings,
} from "./voice-config.mjs";
import { DEFAULT_WAKE_PHRASES } from "./wake-phrases.mjs";

const OLD_FILE = {
  version: 2,
  stt: { engine: "whisper", whisper: { model: "base" } },
  tts: { engine: "av", qwen: { voice: "aiden" } },
};

test("a file written before these sections existed keeps working", () => {
  assert.deepEqual(resolveVoiceSettings(OLD_FILE), {
    voice: DEFAULT_TTS_VOICE,
    rate: DEFAULT_TTS_RATE,
    wakePhrases: DEFAULT_WAKE_PHRASES,
  });
});

test("nothing at all resolves to the defaults", () => {
  for (const config of [undefined, null, 42, "config", [], {}]) {
    const settings = resolveVoiceSettings(config);
    assert.equal(settings.voice, DEFAULT_TTS_VOICE);
    assert.equal(settings.rate, DEFAULT_TTS_RATE);
    assert.deepEqual(settings.wakePhrases, DEFAULT_WAKE_PHRASES);
  }
});

test("the stack's default voice is the installed compact en-GB one", () => {
  assert.equal(DEFAULT_TTS_VOICE, "com.apple.voice.compact.en-GB.Daniel");
});

test("the default rate is 1.3 times the engine default and inside the window", () => {
  assert.equal(DEFAULT_TTS_RATE, 1.3);
  assert.ok(TTS_RATE_MIN < DEFAULT_TTS_RATE && DEFAULT_TTS_RATE <= TTS_RATE_MAX);
});

test("a configured voice and rate are honored", () => {
  const settings = resolveVoiceSettings({
    ...OLD_FILE,
    tts: { ...OLD_FILE.tts, system: { voice: " com.apple.voice.compact.en-US.Samantha ", rate: 1.15 } },
  });
  assert.equal(settings.voice, "com.apple.voice.compact.en-US.Samantha");
  assert.equal(settings.rate, 1.15);
});

test("an unusable rate falls back to the default instead of a session", () => {
  for (const rate of [0.1, 2.5, -1, 0, Number.NaN, Number.POSITIVE_INFINITY, "1.3", null, true]) {
    assert.equal(normalizeRate(rate), DEFAULT_TTS_RATE, "rate " + String(rate));
  }
  assert.equal(normalizeRate(TTS_RATE_MIN), TTS_RATE_MIN);
  assert.equal(normalizeRate(TTS_RATE_MAX), TTS_RATE_MAX);
});

test("an unusable voice falls back to the default instead of the engine's pick", () => {
  for (const voice of [undefined, "", "   ", 42, null, [], {}]) {
    const settings = resolveVoiceSettings({ tts: { system: { voice } } });
    assert.equal(settings.voice, DEFAULT_TTS_VOICE, "voice " + String(voice));
  }
});

test("an explicit voice always wins over the default", () => {
  for (const voice of ["com.apple.voice.compact.en-US.Samantha", " aiden ", DEFAULT_TTS_VOICE]) {
    const settings = resolveVoiceSettings({ tts: { system: { voice } } });
    assert.equal(settings.voice, voice.trim());
  }
});

test("a configured wake phrase list wins over the default", () => {
  assert.deepEqual(resolveVoiceSettings({ wake: { phrases: ["Hey Jarvis"] } }).wakePhrases, [
    "hey jarvis",
  ]);
  assert.deepEqual(resolveVoiceSettings({ wake: {} }).wakePhrases, DEFAULT_WAKE_PHRASES);
  assert.deepEqual(resolveVoiceSettings({ wake: { phrases: [] } }).wakePhrases, DEFAULT_WAKE_PHRASES);
});

test("the settings describe themselves for a notice", () => {
  assert.equal(
    describeVoiceSettings(resolveVoiceSettings(undefined), "av"),
    "rate 1.3x, voice com.apple.voice.compact.en-GB.Daniel, wake jarvis",
  );
  assert.equal(
    describeVoiceSettings({ voice: "Samantha", rate: 1.5, wakePhrases: ["hey jarvis", "computer"] }, "say"),
    "rate 1.5x, voice Samantha, wake hey jarvis, computer",
  );
});

test("the notice never claims a rate the engine cannot take", () => {
  for (const engine of ["qwen", "auto", undefined, "", "open"]) {
    assert.equal(
      describeVoiceSettings({ rate: 1.3, wakePhrases: ["jarvis"] }, engine),
      "rate 1.3x (only av and say have a rate), engine default voice, wake jarvis",
      "engine " + String(engine),
    );
  }
});
