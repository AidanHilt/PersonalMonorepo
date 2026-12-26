import assert from "node:assert/strict";
import { test } from "node:test";

import { CREATURE_TYPES, detectStatblock } from "../detect";

const CREATURE = JSON.stringify({
  name: "Test Guard",
  level: 2,
  size: "medium",
  type: "humanoid",
  traits: "human",
  alignment: "",
  perception: { benchmark: "moderate", note: "", value: "" },
  languages: "Common",
  ac: { benchmark: "high", note: "", value: "" },
  hp: { benchmark: "moderate", note: "", value: "" },
  speed: "25 feet",
  strikes: [{ name: "longsword", type: "Melee", attack: 10, damage: "1d8+4 slashing" }],
});

const HAZARD = JSON.stringify({
  name: "Test Trap",
  level: 3,
  size: "",
  type: "hazard",
  traits: "mechanical, trap",
  stealth: { benchmark: "high", note: "(trained)", value: "" },
  ac: { benchmark: "moderate", note: "", value: "" },
  specials: [{ name: "Falling Blade", type: "offense", actions: "reaction" }],
  pf2monster: { hazard: { complexity: "simple" }, hardness: "5" },
});

const HOMEBREW = JSON.stringify({
  format: 1,
  kind: "adjustment",
  id: "aapoph-serpentfolk",
  name: "Aapoph Serpentfolk",
  group: "Ancestry/Serpentfolk",
  changes: { level: [{ change: 1 }] },
});

test("a creature file is a creature", () => {
  assert.deepEqual(detectStatblock(CREATURE), { kind: "creature", name: "Test Guard", level: 2 });
});

test("a hazard file is a hazard", () => {
  assert.deepEqual(detectStatblock(HAZARD), { kind: "hazard", name: "Test Trap", level: 3 });
});

test("the type is matched without regard to case", () => {
  assert.deepEqual(detectStatblock(JSON.stringify({ name: "Trap", level: 3, type: "Hazard", ac: 20 })), {
    kind: "hazard",
    name: "Trap",
    level: 3,
  });
});

test("statistics can be bare numbers", () => {
  const file = JSON.stringify({ name: "Wolf", level: 1, type: "animal", ac: 15, hp: 24 });
  assert.deepEqual(detectStatblock(file), { kind: "creature", name: "Wolf", level: 1 });
});

test("a creature without a creature type is still a creature", () => {
  for (const type of ["", "-"]) {
    const file = JSON.stringify({ name: "Thing", level: 1, type, hp: 10 });
    assert.deepEqual(detectStatblock(file), { kind: "creature", name: "Thing", level: 1 });
  }
});

test("an app-saved file with an unknown type is a creature", () => {
  const file = JSON.stringify({ name: "Custom", level: 4, type: "custom", hp: 10, pf2monster: {} });
  assert.deepEqual(detectStatblock(file), { kind: "creature", name: "Custom", level: 4 });
});

test("a homebrew adjustment is not a statblock", () => {
  assert.equal(detectStatblock(HOMEBREW), null);
});

test("every creature type MonsterEditor offers is recognized", () => {
  for (const type of CREATURE_TYPES) {
    const file = JSON.stringify({ name: "Thing", level: 0, type, hp: 1 });
    assert.equal(detectStatblock(file)?.kind, "creature", type);
  }
});

test("malformed JSON is not a statblock", () => {
  assert.equal(detectStatblock('{"name": "Wolf", "level": 1,'), null);
  assert.equal(detectStatblock(""), null);
});

test("JSON that is not an object is not a statblock", () => {
  assert.equal(detectStatblock("[]"), null);
  assert.equal(detectStatblock("[1, 2, 3]"), null);
  assert.equal(detectStatblock("42"), null);
  assert.equal(detectStatblock("null"), null);
  assert.equal(detectStatblock('"text"'), null);
});

test("unrelated JSON objects are not statblocks", () => {
  const unrelated = [
    { name: "example", version: "1.0.0", dependencies: { left: "^1.0.0" } },
    { name: "no level", type: "humanoid", hp: 10 },
    { level: 1, type: "humanoid", hp: 10 },
    { name: "no statistics", level: 1, type: "humanoid" },
    { name: "bad level", level: "1", type: "humanoid", hp: 10 },
    { name: "fractional level", level: 1.5, type: "humanoid", hp: 10 },
    { name: "unknown type", level: 1, type: "object", hp: 10 },
    { name: "", level: 1, type: "humanoid", hp: 10 },
  ];
  for (const value of unrelated) {
    assert.equal(detectStatblock(JSON.stringify(value)), null, JSON.stringify(value));
  }
});
