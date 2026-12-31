/**
 * Behaviour of the acknowledgment phrase pools
 * (extensions/patches/picrophone/acknowledgments.mjs).
 */

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

import {
  DEFAULT_PATH,
  createAcknowledgments,
  describeMessage,
  endsWithQuestion,
  mergeConfig,
  messageText,
  messageType,
  phraseLines,
  readPhraseFile,
  selectPhrases,
  validateConfig,
} from "./acknowledgments.mjs";

const INBOX = {
  role: "custom",
  customType: "message-inbox",
  display: true,
  content: 'Inbox message "note" (/tmp/pi-agent-messages/note).\n\nWritten by a producer, not authenticated.\n\nthe deployment is wedged',
  details: { header: "note", body: "the deployment is wedged", path: "/tmp/pi-agent-messages/note" },
  timestamp: 1,
};

function userMessage(text) {
  return { role: "user", content: text, timestamp: 1 };
}

function workspace() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "acknowledgments-"));
  return {
    root,
    file(name, text) {
      const target = path.join(root, name);
      fs.writeFileSync(target, text);
      return target;
    },
  };
}

test("a phrase block is one phrase per line, trimmed, blanks dropped", () => {
  assert.deepEqual(phraseLines("  First.  \n\n Second. \n\tThird.\t\n"), ["First.", "Second.", "Third."]);
  assert.deepEqual(phraseLines("Über allen Gipfeln ist Ruh.\n日本語のフレーズ。"), [
    "Über allen Gipfeln ist Ruh.",
    "日本語のフレーズ。",
  ]);
  assert.deepEqual(phraseLines(undefined), []);
  assert.deepEqual(phraseLines(42), []);
});

test("a message's type is its customType for a custom message, else its role", () => {
  assert.equal(messageType(userMessage("hello")), "user");
  assert.equal(messageType(INBOX), "message-inbox");
  assert.equal(messageType({ role: "custom", customType: "other", content: "" }), "other");
});

test("an inbox message is matched on its body, never on the envelope", () => {
  assert.equal(messageText(INBOX), "the deployment is wedged");
  assert.equal(messageText(userMessage("plain")), "plain");
  assert.equal(
    messageText({ role: "user", content: [{ type: "text", text: "one" }, { type: "text", text: "two" }] }),
    "one\ntwo",
  );
  assert.equal(messageText({ role: "custom", customType: "x", content: "bodyless" }), "bodyless");
});

test("only incoming messages are described", () => {
  assert.deepEqual(describeMessage(userMessage("is it done?")), { type: "user", text: "is it done?" });
  assert.deepEqual(describeMessage(INBOX), { type: "message-inbox", text: "the deployment is wedged" });
  for (const message of [
    { role: "assistant", content: [] },
    { role: "toolResult", content: [] },
    { role: "bashExecution", command: "ls" },
    null,
    undefined,
    "user",
  ]) {
    assert.equal(describeMessage(message), null);
  }
});

test("only a final question mark asks, and nothing else does", () => {
  assert.equal(endsWithQuestion("is it done?"), true);
  assert.equal(endsWithQuestion("is it done?   \n"), true);
  assert.equal(endsWithQuestion("is it done."), false);
  assert.equal(endsWithQuestion("are you sure?!?"), true);
  assert.equal(endsWithQuestion("why?"), true);
  assert.equal(endsWithQuestion(""), false);
});

test("the shipped file is the approved phrase set", () => {
  const read = readPhraseFile(DEFAULT_PATH);
  assert.equal(read.state, "loaded");
  assert.equal(read.problem, null);
  const pools = read.config;
  assert.equal(pools.rules.length, 1);
  assert.equal(pools.rules[0].type, "message-inbox");
  assert.equal(pools.rules[0].contains, null);
  assert.equal(pools.rules[0].pool.length, 20);
  assert.equal(pools.rules[0].pool[0], "A message has arrived.");
  assert.equal(pools.rules[0].pool[19], "Let us see what has arrived.");
  assert.equal(pools.fallback.question.length, 20);
  assert.equal(pools.fallback.question[0], "Let me look into that.");
  assert.equal(pools.fallback.question[14], "Let us find out, shall we?");
  assert.equal(pools.fallback.period.length, 21);
  assert.equal(pools.fallback.period[0], "At once.");
  assert.equal(pools.fallback.period[20], "Are you sure that's a good idea?");
});

test("a malformed file names the problem and never quotes the file", () => {
  const cases = [
    ["phrases: [", /not valid YAML/],
    ["nonsense: true", /unknown key/],
    ["rules: {}", /'rules' must be a list/],
    ["rules:\n  - message_type: user\n    extra: 1\n    phrases: |\n      Hi.\n", /rules\[0\] has unknown key/],
    ["rules:\n  - phrases: |\n      Hi.\n", /rules\[0\]\.message_type/],
    ["rules:\n  - message_type: user\n", /rules\[0\]\.phrases/],
    ["rules:\n  - message_type: user\n    phrases: |\n\n", /rules\[0\]\.phrases/],
    ["fallback: []", /'fallback' must be a mapping/],
    ["fallback:\n  maybe: |\n    Hi.\n", /'fallback' has unknown key/],
    ["fallback:\n  period: |\n\n", /fallback\.period/],
    ["- a list", /must be a mapping/],
  ];
  for (const [text, expected] of cases) {
    const pools = workspace();
    const read = readPhraseFile(pools.file("bad.yaml", text));
    assert.equal(read.state, "unusable");
    assert.equal(read.config, null);
    assert.match(read.problem, expected, "text " + JSON.stringify(text) + " reads as " + read.problem);
    assert.ok(!read.problem.includes("Hi."), "the problem must not quote the phrases");
  }
});

test("a file that is not there is absent, not a problem", () => {
  const pools = workspace();
  const read = readPhraseFile(path.join(pools.root, "missing.yaml"));
  assert.equal(read.state, "absent");
  assert.equal(read.problem, null);
  assert.equal(read.config, null);
});

test("a rule matches by type, then by substring, and the first match wins", () => {
  const config = validateConfig({
    rules: [
      { message_type: "user", contains: "DEPLOY", phrases: "deploy\nship\n" },
      { message_type: "user", phrases: "ask\n" },
      { message_type: "message-inbox", phrases: "inbox\n" },
    ],
    fallback: { question: "question\n", period: "period\n" },
  }).config;
  assert.deepEqual(selectPhrases(config, { type: "user", text: "please DEPLOY it" }), ["deploy", "ship"]);
  assert.deepEqual(selectPhrases(config, { type: "user", text: "ship it to prod" }), ["ask"]);
  assert.deepEqual(selectPhrases(config, { type: "user", text: "what time is it" }), ["ask"]);
  assert.deepEqual(selectPhrases(config, { type: "message-inbox", text: "anything" }), ["inbox"]);
});

test("no rule matching falls back to the punctuation", () => {
  const config = validateConfig({
    rules: [{ message_type: "message-inbox", phrases: "inbox\n" }],
    fallback: { question: "question\n", period: "period\n" },
  }).config;
  assert.deepEqual(selectPhrases(config, { type: "user", text: "why is it slow?" }), ["question"]);
  assert.deepEqual(selectPhrases(config, { type: "user", text: "restart it" }), ["period"]);
  assert.deepEqual(selectPhrases(config, { type: "user", text: "restart it.\n" }), ["period"]);
  assert.deepEqual(selectPhrases(config, { type: "user", text: "" }), ["period"]);
  assert.deepEqual(selectPhrases(config, null), ["period"]);
});

test("a section a per-persona file omits is inherited from the shipped one", () => {
  const shipped = validateConfig({
    rules: [{ message_type: "message-inbox", phrases: "shipped-inbox\n" }],
    fallback: { question: "shipped-question\n", period: "shipped-period\n" },
  }).config;
  const override = validateConfig({
    rules: [{ message_type: "user", phrases: "persona-user\n" }],
  }).config;
  const merged = mergeConfig(shipped, override);
  assert.deepEqual(
    merged.rules.map((rule) => rule.type),
    ["user"],
  );
  assert.deepEqual(merged.fallback, { question: ["shipped-question"], period: ["shipped-period"] });
  assert.deepEqual(mergeConfig(shipped, validateConfig({ fallback: { period: "mine\n" } }).config).fallback, {
    question: ["shipped-question"],
    period: ["mine"],
  });
});

test("the shipped pools answer an inbox message and a typed one", () => {
  const acknowledgments = createAcknowledgments();
  const inbox = acknowledgments.resolve(INBOX);
  assert.equal(inbox.problem, null);
  assert.ok(inbox.phrases.includes("A message has arrived."));
  const question = acknowledgments.resolve(userMessage("is the cluster healthy?"));
  assert.ok(question.phrases.includes("Let me look into that."));
  const period = acknowledgments.resolve(userMessage("restart the deployment"));
  assert.ok(period.phrases.includes("At once."));
});

test("an absent per-persona file is not a problem and the shipped pools answer", () => {
  const pools = workspace();
  const acknowledgments = createAcknowledgments({ overridePath: path.join(pools.root, "acknowledgments.yaml") });
  const resolved = acknowledgments.resolve(INBOX);
  assert.equal(resolved.problem, null);
  assert.ok(resolved.phrases.includes("A message has arrived."));
});

test("a per-persona file replaces the section it states and is re-read per message", () => {
  const pools = workspace();
  const overridePath = pools.file("acknowledgments.yaml", "rules:\n  - message_type: message-inbox\n    phrases: |\n      First version.\n");
  const acknowledgments = createAcknowledgments({ overridePath });
  assert.deepEqual(acknowledgments.resolve(INBOX), { phrases: ["First version."], problem: null });

  fs.writeFileSync(overridePath, "rules:\n  - message_type: message-inbox\n    phrases: |\n      Edited version.\n");
  assert.deepEqual(acknowledgments.resolve(INBOX), { phrases: ["Edited version."], problem: null });

  const inherited = acknowledgments.resolve(userMessage("is it up?"));
  assert.ok(inherited.phrases.includes("Let me look into that."), "the shipped question pool is inherited");
});

test("an unusable per-persona file warns once and falls back to the shipped pools", () => {
  const pools = workspace();
  const overridePath = pools.file("acknowledgments.yaml", "rules: [\n");
  const acknowledgments = createAcknowledgments({ overridePath });
  const resolved = acknowledgments.resolve(INBOX);
  assert.match(resolved.problem, /is not valid YAML/);
  assert.ok(resolved.problem.includes(overridePath));
  assert.ok(!resolved.problem.includes("A message has arrived."));
  assert.ok(resolved.phrases.includes("A message has arrived."));

  fs.writeFileSync(overridePath, "fallback:\n  period: |\n    Mine.\n");
  const fixed = acknowledgments.resolve(userMessage("restart the deployment"));
  assert.equal(fixed.problem, null);
  assert.deepEqual(fixed.phrases, ["Mine."]);
  assert.ok(
    acknowledgments.resolve(INBOX).phrases.includes("A message has arrived."),
    "the shipped inbox rule is inherited when the file states no rules",
  );
});

test("the last resort answers when no file is usable", () => {
  const pools = workspace();
  const acknowledgments = createAcknowledgments({
    defaultPath: path.join(pools.root, "shipped.yaml"),
    overridePath: path.join(pools.root, "acknowledgments.yaml"),
    lastResort: ["Standing by."],
  });
  assert.deepEqual(acknowledgments.resolve(INBOX), { phrases: ["Standing by."], problem: null });
  assert.deepEqual(acknowledgments.resolve(userMessage("well?")), { phrases: ["Standing by."], problem: null });
});
