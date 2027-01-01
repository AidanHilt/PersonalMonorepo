/**
 * Behaviour of the Codex -> Ollama Cloud router
 * (personas/work/agent/extensions/codex-failover-router/index.ts).
 */

import assert from "node:assert/strict";
import { test } from "node:test";

import registerRouter from "./index.ts";

const PRIMARY = { provider: "openai-codex", id: "gpt-6.1-terra" };
const FALLBACK = { provider: "ollama-cloud", id: "glm-5.3-flash" };
const CATALOG = [PRIMARY, FALLBACK];
const VIRTUAL = { provider: "codex-failover", id: "auto" };
const WINDOW_MINUTES = 300;

function setup({ authed = [PRIMARY.provider, FALLBACK.provider], statusUi = true, statusThrows = false } = {}) {
  const statuses = [];
  let definition;
  registerRouter({
    registerVirtualModel(next) {
      definition = next;
    },
  });
  const ctx = {
    ui: statusUi
      ? {
          setStatus(key, text) {
            if (statusThrows) throw new Error("the status bar is unavailable");
            statuses.push({ key, text });
          },
        }
      : undefined,
    modelRegistry: {
      find: (provider, id) => CATALOG.find((model) => model.provider === provider && model.id === id),
      hasConfiguredAuth: (model) => authed.includes(model.provider),
    },
  };
  return { route: (request) => definition.route(request, ctx), statuses };
}

function request(overrides = {}) {
  return { model: VIRTUAL, thinkingLevel: "medium", reason: "user", messages: [], ...overrides };
}

function retry(errorMessage, thinkingLevel = "high") {
  return request({
    reason: "retry",
    failed: { model: PRIMARY, thinkingLevel, message: { stopReason: "error", errorMessage } },
  });
}

function clock(epochSeconds) {
  const when = new Date(epochSeconds * 1000);
  return `${String(when.getHours()).padStart(2, "0")}:${String(when.getMinutes()).padStart(2, "0")}`;
}

function assertWindow(state, minutes) {
  assert.ok(state, "the router opened no fallback window");
  const expected = Math.floor(Date.now() / 1000) + minutes * 60;
  assert.ok(
    Math.abs(state.fallbackUntil - expected) <= 2,
    `fallbackUntil ${state.fallbackUntil} is not within two seconds of ${expected}`,
  );
}

test("a direct request goes to the primary with no state", () => {
  const { route, statuses } = setup();
  const result = route(request({ reason: "direct" }));
  assert.equal(result.model, PRIMARY);
  assert.equal(result.thinkingLevel, "medium");
  assert.equal(result.state, undefined);
  assert.deepEqual(statuses, []);
});

test("a ChatGPT usage-limit retry fails over for the stated window", () => {
  const { route, statuses } = setup();
  const result = route(retry("Codex error: ChatGPT usage limit reached. Try again in 187 min."));
  assert.equal(result.model, FALLBACK);
  assert.equal(result.thinkingLevel, "high");
  assertWindow(result.state, 187);
  assert.equal(statuses.length, 1);
});

test("the usage limit has been reached fails over with and without a stated retry", () => {
  const stated = setup().route(retry("Codex error: The usage limit has been reached. Try again in 42 min."));
  assert.equal(stated.model, FALLBACK);
  assertWindow(stated.state, 42);

  const unstated = setup().route(retry("Codex error: The usage limit has been reached"));
  assert.equal(unstated.model, FALLBACK);
  assertWindow(unstated.state, WINDOW_MINUTES);

  const shouted = setup().route(retry("THE USAGE LIMIT HAS BEEN REACHED"));
  assert.equal(shouted.model, FALLBACK);
  assertWindow(shouted.state, WINDOW_MINUTES);
});

test("unrelated errors and generic rate limits never fail over", () => {
  for (const message of [
    "Codex error: model overloaded",
    "Codex error: rate limit exceeded, please slow down",
    "Codex error: too many requests",
    "",
  ]) {
    const { route, statuses } = setup();
    const result = route(retry(message));
    assert.equal(result.model, PRIMARY, `'${message}' failed over`);
    assert.equal(result.thinkingLevel, "high");
    assert.equal(result.state, undefined);
    assert.equal(statuses.at(-1).text, undefined, `'${message}' left a fallback status`);
  }
});

test("the fallback is sticky while its window is open", () => {
  const { route, statuses } = setup();
  const until = Math.floor(Date.now() / 1000) + 900;
  const continuation = route(
    request({
      reason: "continuation",
      state: { fallbackUntil: until },
      previous: { model: PRIMARY, thinkingLevel: "medium" },
    }),
  );
  assert.equal(continuation.model, FALLBACK);
  assert.equal(continuation.state, undefined);
  assert.equal(statuses.at(-1).key, "codex-failover");
  assert.equal(statuses.at(-1).text, `fallback glm-5.3-flash until ${clock(until)}`);

  const user = route(request({ state: { fallbackUntil: until } }));
  assert.equal(user.model, FALLBACK);
  assert.equal(user.thinkingLevel, "medium");
});

test("a closed window returns to the primary and clears the status", () => {
  const { route, statuses } = setup();
  const expired = route(request({ state: { fallbackUntil: Math.floor(Date.now() / 1000) - 1 } }));
  assert.equal(expired.model, PRIMARY);
  assert.deepEqual(expired.state, { fallbackUntil: 0 });
  assert.equal(statuses.at(-1).key, "codex-failover");
  assert.equal(statuses.at(-1).text, undefined);

  const settled = route(request({ state: { fallbackUntil: 0 } }));
  assert.equal(settled.model, PRIMARY);
  assert.equal(settled.state, undefined);
  assert.equal(statuses.at(-1).text, undefined);
});

test("the status entry names the fallback model and its refill time", () => {
  const { route, statuses } = setup();
  const before = Math.floor(Date.now() / 1000);
  route(retry("Codex error: The usage limit has been reached. Try again in 30 min."));
  const after = Math.floor(Date.now() / 1000);
  assert.equal(statuses.length, 1);
  assert.equal(statuses[0].key, "codex-failover");
  const shown = /^fallback glm-5\.3-flash until (\d{2}):(\d{2})$/.exec(statuses[0].text);
  assert.ok(shown, `unexpected status text ${JSON.stringify(statuses[0].text)}`);
  const plausible = [clock(before + 30 * 60), clock(after + 30 * 60)];
  assert.ok(
    plausible.includes(`${shown[1]}:${shown[2]}`),
    `status time ${shown[1]}:${shown[2]} is not the refill time ${plausible.join(" or ")}`,
  );
});

test("a status bar that is absent or failing never breaks routing", () => {
  const noUi = setup({ statusUi: false });
  assert.equal(noUi.route(retry("The usage limit has been reached")).model, FALLBACK);
  assert.equal(noUi.route(request()).model, PRIMARY);

  const failing = setup({ statusThrows: true });
  assert.equal(failing.route(retry("The usage limit has been reached")).model, FALLBACK);
  const stickyFallback = failing.route(request({ state: { fallbackUntil: Math.floor(Date.now() / 1000) + 60 } }));
  assert.equal(stickyFallback.model, FALLBACK);
});

test("a session with no credentials on either side cannot route", () => {
  const { route } = setup({ authed: [] });
  assert.throws(
    () => route(request()),
    /Neither openai-codex\/gpt-6\.1-terra nor ollama-cloud\/glm-5\.3-flash has credentials/,
  );
});

test("fallback-only credentials route every turn to the fallback", () => {
  const { route } = setup({ authed: [FALLBACK.provider] });
  assert.equal(route(request()).model, FALLBACK);
  assert.equal(route(request({ reason: "direct" })).model, FALLBACK);
  const limited = route(retry("The usage limit has been reached"));
  assert.equal(limited.model, FALLBACK);
  assertWindow(limited.state, WINDOW_MINUTES);
});

test("primary-only credentials stay on the primary during a usage limit", () => {
  const { route, statuses } = setup({ authed: [PRIMARY.provider] });
  const limited = route(retry("The usage limit has been reached"));
  assert.equal(limited.model, PRIMARY);
  assert.equal(limited.state, undefined);
  assert.equal(statuses.at(-1).text, undefined);
});
