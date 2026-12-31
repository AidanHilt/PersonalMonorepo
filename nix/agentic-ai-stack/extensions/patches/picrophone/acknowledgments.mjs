/**
 * The acknowledgment phrase pools: ordered rules keyed by the type of the
 * message being answered, plus the question/period fallback. Both the shipped
 * `acknowledgments.yaml` beside this module and an optional per-persona copy
 * are YAML, so the phrase text is editable without touching code.
 */

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { parse } from "yaml";

/** The shipped phrase file, installed beside this module. */
export const DEFAULT_PATH = fileURLToPath(new URL("./acknowledgments.yaml", import.meta.url));

/** The keys a phrase file may carry at each level; anything else is a typo. */
const ROOT_KEYS = ["rules", "fallback"];
const RULE_KEYS = ["message_type", "contains", "phrases"];
const FALLBACK_KEYS = ["question", "period"];

/** The message roles an acknowledgment answers. */
const INCOMING_ROLES = ["user", "custom"];

/**
 * The phrases of one YAML block scalar, one per line, with blank lines and
 * surrounding whitespace dropped.
 * @param {unknown} text
 * @returns {string[]}
 */
export function phraseLines(text) {
  if (typeof text !== "string") return [];
  return text
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line !== "");
}

/**
 * The type a rule matches: a custom message's own `customType` (inbox
 * messages are `message-inbox`), otherwise the message's role.
 * @param {any} message
 * @returns {string}
 */
export function messageType(message) {
  if (message.role === "custom") return typeof message.customType === "string" ? message.customType : "";
  return typeof message.role === "string" ? message.role : "";
}

/**
 * The text a rule's `contains` is matched against and the punctuation
 * fallback reads. A custom message's own `details.body` wins over its content,
 * which for an inbox message is the generated envelope around that body.
 * @param {any} message
 * @returns {string}
 */
export function messageText(message) {
  const details = message.details;
  const body = details && typeof details === "object" ? details.body : undefined;
  if (typeof body === "string" && body.trim()) return body;
  const content = message.content;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .filter((block) => block && block.type === "text" && typeof block.text === "string")
    .map((block) => block.text)
    .join("\n");
}

/**
 * What an acknowledgment needs to know about an incoming message, or null for
 * every message that is not one (assistant, tool result, and so on).
 * @param {any} message
 * @returns {{ type: string, text: string } | null}
 */
export function describeMessage(message) {
  if (!message || typeof message !== "object") return null;
  if (!INCOMING_ROLES.includes(message.role)) return null;
  return { type: messageType(message), text: messageText(message) };
}

/**
 * Whether the text ends in a question, ignoring trailing whitespace.
 * @param {string} text
 * @returns {boolean}
 */
export function endsWithQuestion(text) {
  return text.trimEnd().endsWith("?");
}

/**
 * A parsed phrase file: its rules in file order (`null` when the file omitted
 * the section), and its fallback pools (`null` per omitted pool).
 * @typedef {object} PhraseConfig
 * @property {Array<{ type: string, contains: string | null, pool: string[] }> | null} rules
 * @property {{ question: string[] | null, period: string[] | null }} fallback
 */

/**
 * Validate a parsed YAML document. A returned problem never quotes the file,
 * so a phrase list cannot leak into a log or a notification.
 * @param {unknown} raw
 * @returns {{ config: PhraseConfig, problem: null } | { config: null, problem: string }}
 */
export function validateConfig(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { config: null, problem: "the file must be a mapping with 'rules' and 'fallback' sections" };
  }
  const unknownRoot = Object.keys(raw).filter((key) => !ROOT_KEYS.includes(key));
  if (unknownRoot.length) return { config: null, problem: "unknown key(s) " + unknownRoot.join(", ") };

  const config = { rules: null, fallback: { question: null, period: null } };

  if (raw.rules !== undefined) {
    if (!Array.isArray(raw.rules)) return { config: null, problem: "'rules' must be a list" };
    const rules = [];
    for (const [index, rule] of raw.rules.entries()) {
      const at = "rules[" + index + "]";
      if (!rule || typeof rule !== "object" || Array.isArray(rule)) {
        return { config: null, problem: at + " must be a mapping" };
      }
      const unknown = Object.keys(rule).filter((key) => !RULE_KEYS.includes(key));
      if (unknown.length) return { config: null, problem: at + " has unknown key(s) " + unknown.join(", ") };
      if (typeof rule.message_type !== "string" || !rule.message_type.trim()) {
        return { config: null, problem: at + ".message_type must be a non-empty string" };
      }
      if (rule.contains !== undefined && typeof rule.contains !== "string") {
        return { config: null, problem: at + ".contains must be a string" };
      }
      const pool = phraseLines(rule.phrases);
      if (!pool.length) {
        return { config: null, problem: at + ".phrases must be a block of phrases, one per line" };
      }
      const contains = rule.contains === undefined ? "" : rule.contains.trim().toLowerCase();
      rules.push({ type: rule.message_type.trim().toLowerCase(), contains: contains || null, pool });
    }
    config.rules = rules;
  }

  if (raw.fallback !== undefined) {
    if (!raw.fallback || typeof raw.fallback !== "object" || Array.isArray(raw.fallback)) {
      return { config: null, problem: "'fallback' must be a mapping" };
    }
    const unknown = Object.keys(raw.fallback).filter((key) => !FALLBACK_KEYS.includes(key));
    if (unknown.length) return { config: null, problem: "'fallback' has unknown key(s) " + unknown.join(", ") };
    for (const pool of FALLBACK_KEYS) {
      if (raw.fallback[pool] === undefined) continue;
      const phrases = phraseLines(raw.fallback[pool]);
      if (!phrases.length) {
        return { config: null, problem: "fallback." + pool + " must be a block of phrases, one per line" };
      }
      config.fallback[pool] = phrases;
    }
  }

  return { config, problem: null };
}

/**
 * The first line of a YAML parser message: where the error is, never what the
 * file said.
 * @param {unknown} error
 * @returns {string}
 */
function yamlErrorLine(error) {
  const message = error instanceof Error ? error.message : String(error);
  const line = message.split("\n")[0].trim().replace(/:$/, "");
  return line || "unknown YAML error";
}

/**
 * Read and validate one phrase file.
 * @param {string} path
 * @returns {{ state: "absent" | "unusable" | "loaded", config: PhraseConfig | null, problem: string | null }}
 */
export function readPhraseFile(path) {
  let text;
  try {
    text = readFileSync(path, "utf8");
  } catch (error) {
    const code = error && error.code === "ENOENT" ? "absent" : "unusable";
    const reason = error && error.code ? error.code : "unknown error";
    return {
      state: code,
      config: null,
      problem: code === "absent" ? null : path + " cannot be read (" + reason + "); using the shipped defaults.",
    };
  }
  let raw;
  try {
    raw = parse(text);
  } catch (error) {
    return {
      state: "unusable",
      config: null,
      problem: path + " is not valid YAML (" + yamlErrorLine(error) + "); using the shipped defaults.",
    };
  }
  const validated = validateConfig(raw);
  if (validated.problem !== null) {
    return {
      state: "unusable",
      config: null,
      problem: path + " is not a usable phrase file: " + validated.problem + "; using the shipped defaults.",
    };
  }
  return { state: "loaded", config: validated.config, problem: null };
}

/**
 * Layer a persona's file over the shipped one: a section it states replaces
 * that section, and one it omits is inherited.
 * @param {PhraseConfig | null} base
 * @param {PhraseConfig} override
 * @returns {PhraseConfig}
 */
export function mergeConfig(base, override) {
  return {
    rules: override.rules !== null ? override.rules : base ? base.rules : [],
    fallback: {
      question:
        override.fallback.question !== null
          ? override.fallback.question
          : base && base.fallback.question
            ? base.fallback.question
            : [],
      period:
        override.fallback.period !== null
          ? override.fallback.period
          : base && base.fallback.period
            ? base.fallback.period
            : [],
    },
  };
}

/**
 * The phrase pool for one incoming message: the first rule whose type matches
 * (and whose `contains` is absent from its text), else the question pool for a
 * text that ends in `?`, else the period pool.
 * @param {PhraseConfig | null} config
 * @param {{ type: string, text: string } | null} message
 * @returns {string[]}
 */
export function selectPhrases(config, message) {
  const text = message && typeof message.text === "string" ? message.text : "";
  const type = message && typeof message.type === "string" ? message.type.toLowerCase() : "";
  if (config && type) {
    for (const rule of config.rules || []) {
      if (rule.type !== type) continue;
      if (rule.contains !== null && !text.toLowerCase().includes(rule.contains)) continue;
      return rule.pool;
    }
  }
  const fallback = config ? config.fallback : { question: [], period: [] };
  return endsWithQuestion(text) ? fallback.question || [] : fallback.period || [];
}

/**
 * @typedef {object} AcknowledgmentsOptions
 * @property {string} [defaultPath] The shipped phrase file.
 * @property {string | null} [overridePath] A per-persona phrase file, if the
 *   caller has one; a file that is absent is not a problem.
 * @property {string[]} [lastResort] Phrases used when no file is usable.
 */

/**
 * A phrase resolver that re-reads its files on every call, so an edit applies
 * to the next message without a restart.
 * @param {AcknowledgmentsOptions} [options]
 */
export function createAcknowledgments(options = {}) {
  const defaultPath = typeof options.defaultPath === "string" ? options.defaultPath : DEFAULT_PATH;
  const overridePath = typeof options.overridePath === "string" ? options.overridePath : null;
  const lastResort = Array.isArray(options.lastResort)
    ? options.lastResort.filter((phrase) => typeof phrase === "string" && phrase.trim())
    : [];

  /**
   * The pool for one message, plus the one thing worth telling the user when a
   * file could not be used.
   * @param {any} message
   * @returns {{ phrases: string[], problem: string | null }}
   */
  function resolve(message) {
    const shipped = readPhraseFile(defaultPath);
    let config = shipped.config;
    let problem = shipped.problem;
    if (overridePath !== null) {
      const override = readPhraseFile(overridePath);
      if (override.state === "unusable") problem = override.problem;
      else if (override.config !== null) config = mergeConfig(config, override.config);
    }
    const phrases = selectPhrases(config, describeMessage(message));
    return { phrases: phrases.length ? phrases : lastResort, problem };
  }

  return { resolve };
}
