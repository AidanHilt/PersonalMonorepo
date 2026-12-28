// Recognizes the JSON files pf2monster saves: one creature or hazard per
// file, the website's format plus the app's own "pf2monster" key.

export type StatblockKind = "creature" | "hazard";

export interface Statblock {
  readonly kind: StatblockKind;
  readonly name: string;
  readonly level: number;
}

// MonsterEditor's Type choices: the creature types a statblock can have.
export const CREATURE_TYPES: readonly string[] = [
  "aberration",
  "animal",
  "astral",
  "beast",
  "celestial",
  "construct",
  "dragon",
  "elemental",
  "ethereal",
  "fey",
  "fiend",
  "fungus",
  "humanoid",
  "monitor",
  "ooze",
  "plant",
  "spirit",
  "undead",
];

const HAZARD_TYPE = "hazard";

// Keys Monster::fromJson reads as statistics; a statblock has at least one.
const STAT_KEYS: readonly string[] = [
  "ac",
  "fortitude",
  "reflex",
  "will",
  "perception",
  "hp",
  "stealth",
  "spellattack",
  "spelldc",
  "strength",
  "dexterity",
  "constitution",
  "intelligence",
  "wisdom",
  "charisma",
];

// The app's own data, and the key homebrew files carry instead of statistics.
const OWN_KEY = "pf2monster";

// A statblock is a few kilobytes; anything this size is some other JSON.
export const MAX_SOURCE_LENGTH = 2 * 1024 * 1024;

export function detectStatblockJson(value: unknown): Statblock | null {
  if (!isRecord(value)) {
    return null;
  }
  // Homebrew adjustments, templates and roadmaps are JSON objects with a
  // "kind" and a "format" too: never statblocks.
  if (typeof value["kind"] === "string" || value["format"] !== undefined) {
    return null;
  }
  const name = value["name"];
  if (typeof name !== "string" || name.trim() === "") {
    return null;
  }
  const level = value["level"];
  if (typeof level !== "number" || !Number.isInteger(level)) {
    return null;
  }
  const type = value["type"];
  if (typeof type !== "string") {
    return null;
  }
  if (!STAT_KEYS.some((key) => isStatistic(value[key]))) {
    return null;
  }
  const lowered = type.toLowerCase();
  if (lowered === HAZARD_TYPE) {
    return { kind: "hazard", name, level };
  }
  if (CREATURE_TYPES.includes(lowered) || lowered === "" || lowered === "-") {
    return { kind: "creature", name, level };
  }
  // A file the app saved carries its own key, whatever its type reads.
  if (isRecord(value[OWN_KEY])) {
    return { kind: "creature", name, level };
  }
  return null;
}

export function detectStatblock(text: string): Statblock | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return null;
  }
  return detectStatblockJson(parsed);
}

// What a tab holds, as far as the editor-title menus need to know.
export interface SourceFacts {
  readonly scheme: string;
  readonly fsPath: string;
  readonly enabled: boolean;
  readonly trusted: boolean;
  // The tab's text, asked for only once the tab itself can hold a statblock.
  readonly text: () => string | undefined;
}

// A recognized file-backed statblock in a trusted workspace with the
// extension enabled: the only tab whose menus act on a JSON file.
export function isStatblockSource(facts: SourceFacts): boolean {
  if (!facts.enabled || !facts.trusted) {
    return false;
  }
  if (facts.scheme !== "file" || !facts.fsPath.toLowerCase().endsWith(".json")) {
    return false;
  }
  const text = facts.text();
  if (text === undefined || text.length > MAX_SOURCE_LENGTH) {
    return false;
  }
  return detectStatblock(text) !== null;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

// A statistic holds a bare number or text, or the website's
// {"benchmark", "note", "value"} object.
function isStatistic(value: unknown): boolean {
  return typeof value === "number" || typeof value === "string" || isRecord(value);
}
