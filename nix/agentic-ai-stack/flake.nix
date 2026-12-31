# LARGE-FILE: This file exceeds 500 lines.
{
  description = "Pi sandbox stack: nono (Landlock/Seatbelt)-based sandboxed Pi coding agent -- work profile, launcher, approval helper, ps/attach/stop/shell wrappers, and the nono-sandbox extension/skill";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    flake-utils.url = "github:numtide/flake-utils";

    # This stack flake -- not nix/mono-flake -- owns provisioning `pi` and
    # `nono` from plain nixpkgs-unstable.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    scripts = {
      url = "github:aidanhilt/PersonalMonorepo/project-rockhard/backup-audit?dir=nix/scripts";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agent-skills = {
      url = "github:Kyure-A/agent-skills-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Build-time skill source: samber/cc-skills-golang, skills under skills/.
    # Not a flake: fetched as plain source, pinned by flake.lock.
    skills-golang = {
      url = "github:samber/cc-skills-golang";
      flake = false;
    };

    # Build-time skill source: LukasNiessen/kubernetes-skill, whose SKILL.md
    # sits at the repo root rather than under skills/.
    skills-kubernetes = {
      url = "github:LukasNiessen/kubernetes-skill";
      flake = false;
    };

    # Build-time skill source: michalzubkowicz/nixos-management-skill, whose
    # skill directory is nixos-managing/ one level below the repo root.
    skills-nixos = {
      url = "github:michalzubkowicz/nixos-management-skill";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-unstable,
      flake-utils,
      scripts,
      agent-skills,
      skills-golang,
      skills-kubernetes,
      skills-nixos,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
        };

        # Plain, un-overlaid nixpkgs-unstable. Only `nono` and
        # `pi-coding-agent` come from here; everything else stays on `nixpkgs`.
        pkgsUnstable = import nixpkgs-unstable {
          inherit system;
        };

        extraPackages = [
          pkgs.coreutils
          pkgs.bash-completion
        ];

        mkAppWithDrv =
          { drv }:
          flake-utils.lib.mkApp { inherit drv; }
          // {
            inherit drv;
          };

        # Test for extra-extensions.nix's picrophoneOpenDiagnostics: a fake
        # clock and a fake child, so nothing spawns a process or opens a socket.
        picrophoneOpenDiagnosticsTest = ''
          import assert from "node:assert/strict";
          import { test } from "node:test";

          import {
            OPEN_CONNECT_TIMEOUT_MS,
            OPEN_STDERR_LIMIT,
            createOpenLaunch,
            createStderrBuffer,
            messageTypeName,
          } from "./open-diagnostics.mjs";

          function fakeChild() {
            const data = [];
            return {
              stderr: {
                on(event, listener) {
                  data.push(listener);
                },
              },
              stderrData(text) {
                for (const listener of data) listener(text);
              },
            };
          }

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

          function harness(overrides = {}) {
            const clock = fakeClock();
            const warnings = [];
            const logs = [];
            let cleans = 0;
            const launch = createOpenLaunch({
              ...overrides,
              onMessage: (message) => warnings.push(message.message),
              cleanup: () => {
                cleans += 1;
              },
              log: (message) => logs.push(message),
              schedule: (run, ms) => clock.schedule(run, ms),
              cancel: (timer) => clock.cancel(timer),
            });
            return { launch, clock, warnings, logs, child: fakeChild(), cleans: () => cleans };
          }

          test("a spawn error warns once, releases the socket and drops the timeout", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.track(child);

            launch.spawnFailed(Object.assign(new Error("voice launch helper is not configured"), { code: "ENOENT" }));

            assert.deepEqual(warnings, [
              "failed to launch Picrophone.app (could not start the launch: voice launch helper is not configured)",
            ]);
            assert.equal(cleans(), 1);
            assert.equal(clock.pending.length, 0, "a reported failure must cancel the timeout");
          });

          test("a non-zero open exit quotes its status and the bounded stderr tail", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.track(child);

            child.stderrData("LSApplicationCheckIn() failed");
            child.stderrData("LSOpenURLsWithRole() failed with error -10810 for Picrophone.app");
            launch.exited(1);

            assert.equal(warnings.length, 1);
            assert.match(warnings[0], /open exited with status 1/);
            assert.match(warnings[0], /error -10810/);
            assert.equal(cleans(), 1);
            assert.equal(clock.pending.length, 0);
          });

          test("an open exit by signal is reported as such", () => {
            const { launch, warnings, child } = harness();
            launch.track(child);

            launch.exited(null, "SIGKILL");

            assert.equal(warnings.length, 1);
            assert.match(warnings[0], /open was killed by SIGKILL/);
          });

          test("a zero open exit is expected: the app connects separately", () => {
            const { launch, warnings, child, cleans } = harness();
            launch.track(child);

            launch.exited(0);

            assert.deepEqual(warnings, []);
            assert.equal(cleans(), 0);
          });

          test("an app that never connects warns once after the timeout, then cleans up", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.track(child);

            assert.equal(clock.pending.length, 1);
            assert.equal(clock.pending[0].ms, OPEN_CONNECT_TIMEOUT_MS);
            clock.fire();

            assert.deepEqual(warnings, [
              "failed to launch Picrophone.app (nothing connected within 30s)",
            ]);
            assert.equal(cleans(), 1);
          });

          test("a late failure after the timeout warns and cleans up only once", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.track(child);
            launch.exited(0);
            clock.fire();

            child.stderrData("too late");
            launch.exited(1);

            assert.equal(warnings.length, 1);
            assert.match(warnings[0], /nothing connected within 30s/);
            assert.equal(cleans(), 1);
          });

          test("a connection cancels the timeout and silences later events", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.track(child);

            launch.connected();
            assert.equal(clock.pending.length, 0, "connecting must cancel the timeout");

            launch.exited(0);
            launch.exited(1, null);
            launch.spawnFailed(new Error("late"));
            clock.fire();

            assert.deepEqual(warnings, []);
            assert.equal(cleans(), 0);
          });

          test("stopping the session silences every later event", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.track(child);

            launch.stopped();
            assert.equal(clock.pending.length, 0, "stopping must cancel the timeout");

            launch.exited(1);
            clock.fire();
            launch.spawnFailed(new Error("late"));

            assert.deepEqual(warnings, []);
            assert.equal(cleans(), 0);
          });

          test("a stop before the launch is tracked stays silent", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.stopped();

            launch.track(child);
            launch.exited(1);

            assert.deepEqual(warnings, []);
            assert.equal(clock.pending.length, 0);
            assert.equal(cleans(), 0);
          });

          test("a socket that cannot be created is reported as a bind failure", () => {
            const { launch, clock, warnings, child, cleans } = harness();
            launch.track(child);

            launch.listenFailed("listen EPERM: operation not permitted");

            assert.equal(warnings.length, 1);
            assert.match(warnings[0], /could not create the voice socket/);
            assert.match(warnings[0], /EPERM/);
            assert.equal(cleans(), 1);
            assert.equal(clock.pending.length, 0);
          });

          test("the timeout is configurable and reads out in seconds or milliseconds", () => {
            const millis = harness({ timeoutMs: 2500 });
            millis.launch.track(millis.child);
            assert.equal(millis.clock.pending[0].ms, 2500);
            millis.clock.fire();
            assert.match(millis.warnings[0], /nothing connected within 2500ms/);

            const seconds = harness({ timeoutMs: 15000 });
            seconds.launch.track(seconds.child);
            seconds.clock.fire();
            assert.match(seconds.warnings[0], /nothing connected within 15s/);
          });

          test("the stderr buffer keeps only its tail, bounded and on one line", () => {
            const bounded = createStderrBuffer(10);
            bounded.push("1234567890abc");
            assert.equal(bounded.excerpt(), "…4567890abc");

            const flat = createStderrBuffer();
            flat.push("  first\n\n\tsecond  ");
            assert.equal(flat.excerpt(), "first second");

            const huge = createStderrBuffer();
            huge.push("x".repeat(OPEN_STDERR_LIMIT * 2));
            assert.ok(huge.excerpt().length <= 401, "the excerpt stays notification-sized");
          });

          test("only the message type survives logging", () => {
            assert.equal(messageTypeName({ type: "final", text: "a spoken secret" }), "final");
            assert.equal(messageTypeName({ type: "partial", text: "a spoken secret" }), "partial");
            assert.equal(messageTypeName("raw line"), "unknown");
            assert.equal(messageTypeName(null), "unknown");
          });
        '';

        # Test for extra-extensions.nix's picrophoneVoiceLaunch: a fake clock and
        # a fake socket, so nothing opens a connection or starts a process.
        picrophoneVoiceLaunchTest = ''
          import assert from "node:assert/strict";
          import { EventEmitter } from "node:events";
          import { test } from "node:test";

          import {
            VOICE_LAUNCH_NOT_ENABLED,
            VOICE_LAUNCH_RESPONSE_LIMIT,
            VOICE_LAUNCH_SOCKET_VAR,
            VOICE_LAUNCH_TIMEOUT_MS,
            VOICE_LAUNCH_TOKEN_VAR,
            requestVoiceLaunch,
          } from "./voice-launch.mjs";

          const STT_SOCKET = "/tmp/picrophone/stt-4242-1700000000.sock";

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
              ended: false,
              destroyed: false,
              on(event, listener) {
                emitter.on(event, listener);
                return socket;
              },
              setEncoding() {},
              write(text) {
                socket.written.push(text);
              },
              end() {
                socket.ended = true;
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
            const launch = requestVoiceLaunch({
              env: options.env || {},
              argv: options.argv || ["stt", "--socket", STT_SOCKET, "--engine", "apple"],
              log: (message) => logs.push(message),
              connect: (path) => {
                connects.push(path);
                if (options.connectThrows) throw new Error("no such socket");
                return socket;
              },
              schedule: (run, ms) => clock.schedule(run, ms),
              cancel: (timer) => clock.cancel(timer),
            });
            launch.on("error", (error) => errors.push(error.message));
            launch.on("close", (code) => closes.push(code));
            return { launch, socket, clock, errors, closes, logs, connects };
          }

          const enabled = {
            [VOICE_LAUNCH_SOCKET_VAR]: "/tmp/pi-voice-abc/launch.sock",
            [VOICE_LAUNCH_TOKEN_VAR]: "0f1e2d3c",
          };

          test("without the helper it reports the actionable warning and connects to nothing", () => {
            const { socket, clock, errors, logs, connects } = harness({ env: {} });

            assert.deepEqual(connects, []);
            assert.deepEqual(errors, []);
            assert.deepEqual(logs, [VOICE_LAUNCH_NOT_ENABLED]);
            assert.equal(clock.pending.length, 1);
            assert.equal(clock.pending[0].ms, 0, "the warning is delivered asynchronously");

            clock.fire();

            assert.deepEqual(errors, [VOICE_LAUNCH_NOT_ENABLED]);
            assert.match(errors[0], /--voice/);
            assert.equal(socket.written.length, 0, "nothing may be launched without the helper");
          });

          test("exactly one token-authenticated request travels, with no executable or app", () => {
            const { socket, errors, closes } = harness({ env: enabled });

            socket.emit("connect");
            assert.equal(socket.written.length, 1);
            assert.ok(socket.written[0].endsWith("\n"), "the request is newline-terminated");
            const request = JSON.parse(socket.written[0]);
            assert.deepEqual(Object.keys(request).sort(), ["argv", "token"]);
            assert.equal(request.token, enabled[VOICE_LAUNCH_TOKEN_VAR]);
            assert.deepEqual(request.argv, ["stt", "--socket", STT_SOCKET, "--engine", "apple"]);
            assert.equal(socket.written[0].includes("open"), false, "the request names no executable");
            assert.equal(socket.written[0].includes("Picrophone.app"), false, "the request names no app");

            socket.emit("data", '{"ok":true}\n');

            assert.deepEqual(errors, []);
            assert.deepEqual(closes, [0]);
            assert.equal(socket.destroyed, true, "the request socket is released");
          });

          test("an accepted launch leaves the caller waiting for the app to dial back", () => {
            const { socket, clock, closes } = harness({ env: enabled });
            socket.emit("connect");
            socket.emit("data", '{"ok":true}\n');
            assert.deepEqual(closes, [0]);
            assert.deepEqual(clock.pending, [], "the request timeout is dropped once answered");
          });

          test("a refusal quotes the helper's bounded reason", () => {
            const { socket, errors, closes } = harness({ env: enabled });
            socket.emit("connect");
            socket.emit("data", '{"ok":false,"error":"invalid session token"}\n');

            assert.deepEqual(closes, []);
            assert.equal(errors.length, 1);
            assert.match(errors[0], /refused the launch/);
            assert.match(errors[0], /invalid session token/);
          });

          test("an answer without a reason still reports the refusal", () => {
            const { socket, errors } = harness({ env: enabled });
            socket.emit("connect");
            socket.emit("data", '{"ok":false}\n');
            assert.match(errors[0], /no reason given/);
          });

          test("a socket error, a bare close and a timeout each warn once", () => {
            const failed = harness({ env: enabled });
            failed.socket.emit("error", new Error("connect ENOENT"));
            assert.equal(failed.errors.length, 1);
            assert.match(failed.errors[0], /could not reach the voice launch helper/);
            assert.match(failed.errors[0], /connect ENOENT/);

            const closed = harness({ env: enabled });
            closed.socket.emit("close");
            assert.equal(closed.errors.length, 1);
            assert.match(closed.errors[0], /without answering/);

            const timedOut = harness({ env: enabled });
            assert.equal(timedOut.clock.pending[0].ms, VOICE_LAUNCH_TIMEOUT_MS);
            timedOut.clock.fire();
            assert.equal(timedOut.errors.length, 1);
            assert.match(timedOut.errors[0], /did not answer within 10s/);
          });

          test("an oversized, malformed or unparseable answer is refused", () => {
            const huge = harness({ env: enabled });
            huge.socket.emit("connect");
            huge.socket.emit("data", "x".repeat(VOICE_LAUNCH_RESPONSE_LIMIT + 1));
            assert.equal(huge.errors.length, 1);
            assert.match(huge.errors[0], /larger than/);

            const malformed = harness({ env: enabled });
            malformed.socket.emit("connect");
            malformed.socket.emit("data", "not json\n");
            assert.match(malformed.errors[0], /not JSON/);
          });

          test("a transport that cannot be created is reported, not thrown", () => {
            const { clock, errors } = harness({ env: enabled, connectThrows: true });
            assert.deepEqual(errors, []);
            assert.equal(clock.pending.length, 1, "the request timeout is dropped first");
            clock.fire();
            assert.equal(errors.length, 1);
            assert.match(errors[0], /could not reach the voice launch helper/);
          });

          test("nothing after the first outcome reports a second one", () => {
            const { socket, clock, errors, closes } = harness({ env: enabled });
            socket.emit("connect");
            socket.emit("data", '{"ok":true}\n');

            socket.emit("data", '{"ok":false,"error":"late"}\n');
            socket.emit("error", new Error("late"));
            socket.emit("close");
            clock.fire();

            assert.deepEqual(errors, []);
            assert.deepEqual(closes, [0]);
          });
        '';

        # Test for extra-extensions.nix's picrophoneWakePhrases: every case goes
        # through the payload's own decision logic, with no pi, socket or audio
        # device.
        picrophoneWakePhrasesTest = ''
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
        '';

        # Test for extra-extensions.nix's picrophoneAckTimer: a fake clock with an
        # injected pick, so nothing waits or speaks.
        picrophoneAckTimerTest = ''
          import assert from "node:assert/strict";
          import { test } from "node:test";

          import { ACK_DELAY_MS, ACK_PHRASES, createAcknowledgment } from "./ack-timer.mjs";

          function fakeClock() {
            const timers = [];
            return {
              schedule(run, ms) {
                const timer = { run, ms, cancelled: false };
                timers.push(timer);
                return timer;
              },
              clear(timer) {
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

          function harness(options = {}) {
            const clock = fakeClock();
            const spoken = [];
            const logs = [];
            const ack = createAcknowledgment({
              phrases: options.phrases,
              delayMs: options.delayMs,
              random: options.random,
              acknowledge: (phrase) => spoken.push(phrase),
              log: (message) => logs.push(message),
              schedule: (run, ms) => clock.schedule(run, ms),
              clear: (timer) => clock.clear(timer),
            });
            return { ack, clock, spoken, logs };
          }

          test("a silent turn is acknowledged once, after two seconds", () => {
            const { ack, clock, spoken } = harness();
            assert.equal(ACK_DELAY_MS, 2000);
            ack.start();
            assert.equal(clock.pending.length, 1);
            assert.equal(clock.pending[0].ms, 2000, "the acknowledgment waits two seconds");
            assert.deepEqual(spoken, [], "nothing is said before the delay");
            clock.fire();
            assert.equal(spoken.length, 1);
            assert.ok(ACK_PHRASES.includes(spoken[0]), "a preprogrammed acknowledgment is spoken");
          });

          test("a reply that speaks first is its own acknowledgment", () => {
            const { ack, clock, spoken, logs } = harness();
            ack.start();
            ack.cancel("the reply started speaking");
            assert.deepEqual(clock.pending, [], "the timer is cleared, not left to fire");
            clock.fire();
            assert.deepEqual(spoken, []);
            assert.equal(logs.length, 1);
            assert.match(logs[0], /cancelled \(the reply started speaking\)/);
          });

          test("the turn ending before the delay cancels the acknowledgment", () => {
            const { ack, clock, spoken } = harness();
            ack.start();
            ack.cancel("the turn ended");
            clock.fire();
            assert.deepEqual(spoken, []);
            assert.deepEqual(clock.pending, []);
          });

          test("cancelling a fired acknowledgment is silent and changes nothing", () => {
            const { ack, clock, spoken, logs } = harness();
            ack.start();
            clock.fire();
            ack.cancel("late");
            assert.equal(spoken.length, 1);
            assert.equal(logs.filter((line) => line.includes("cancelled")).length, 0);
          });

          test("a fired acknowledgment never fires twice", () => {
            const { ack, clock, spoken } = harness();
            ack.start();
            clock.fire();
            ack.start();
            clock.fire();
            assert.equal(spoken.length, 1);
            assert.deepEqual(clock.pending, []);
          });

          test("starting twice schedules one acknowledgment", () => {
            const { ack, clock, spoken } = harness();
            ack.start();
            ack.start();
            assert.equal(clock.pending.length, 1);
            clock.fire();
            assert.equal(spoken.length, 1);
          });

          test("the pick is random, bounded and never undefined", () => {
            for (const [draw, want] of [
              [() => 0, ACK_PHRASES[0]],
              [() => 0.999, ACK_PHRASES[ACK_PHRASES.length - 1]],
              [() => 1, ACK_PHRASES[ACK_PHRASES.length - 1]],
              [() => Number.NaN, ACK_PHRASES[0]],
              [() => -1, ACK_PHRASES[0]],
            ]) {
              const { ack, clock, spoken } = harness({ random: draw });
              ack.start();
              clock.fire();
              assert.deepEqual(spoken, [want]);
            }
          });

          test("a session with no acknowledgment text says nothing", () => {
            const { ack, clock, spoken } = harness({ phrases: [] });
            ack.start();
            assert.deepEqual(clock.pending, []);
            clock.fire();
            assert.deepEqual(spoken, []);
          });
        '';

        # Test for extra-extensions.nix's picrophoneFollowUpWindow: a fake clock,
        # so nothing waits, speaks or talks to pi.
        picrophoneFollowUpWindowTest = ''
          import assert from "node:assert/strict";
          import { test } from "node:test";

          import { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./follow-up-window.mjs";

          function fakeClock() {
            const timers = [];
            let time = 0;
            return {
              now: () => time,
              schedule(run, ms) {
                const timer = { run, ms, due: time + ms, cancelled: false };
                timers.push(timer);
                return timer;
              },
              clear(timer) {
                timer.cancelled = true;
              },
              get pending() {
                return timers.filter((timer) => !timer.cancelled);
              },
              advance(ms) {
                time += ms;
                for (const timer of this.pending) {
                  if (timer.due > time) continue;
                  timer.cancelled = true;
                  timer.run();
                }
              },
            };
          }

          function harness(options = {}) {
            const clock = fakeClock();
            const logs = [];
            const window = createFollowUpWindow({
              ...options,
              now: () => clock.now(),
              schedule: (run, ms) => clock.schedule(run, ms),
              clear: (timer) => clock.clear(timer),
              log: (message) => logs.push(message),
            });
            return { window, clock, logs };
          }

          test("a session starts with no follow-up window", () => {
            const { window, clock, logs } = harness();
            assert.equal(FOLLOW_UP_WINDOW_MS, 60000);
            assert.equal(window.isOpen(), false);
            assert.deepEqual(clock.pending, []);
            assert.deepEqual(logs, []);
          });

          test("a reply opens it for exactly one minute", () => {
            const { window, clock } = harness();
            window.arm();
            assert.equal(clock.pending.length, 1);
            assert.equal(clock.pending[0].ms, 60000, "the window lasts one minute");
            assert.equal(window.isOpen(), true);
            clock.advance(FOLLOW_UP_WINDOW_MS - 1);
            assert.equal(window.isOpen(), true, "the last millisecond is still inside");
            clock.advance(1);
            assert.equal(window.isOpen(), false, "the minute is over");
            assert.deepEqual(clock.pending, [], "the expiry is not left pending");
          });

          test("each completed reply restarts the minute", () => {
            const { window, clock, logs } = harness();
            window.arm();
            clock.advance(30000);
            window.arm();
            assert.equal(clock.pending.length, 1, "the earlier expiry is dropped, not stacked");
            clock.advance(30000);
            assert.equal(window.isOpen(), true, "the second reply restarted the minute");
            clock.advance(30000);
            assert.equal(window.isOpen(), false);
            assert.equal(logs.filter((line) => line.includes("open for")).length, 2);
          });

          test("a barge-in closes it and takes the pending expiry with it", () => {
            const { window, clock, logs } = harness();
            window.arm();
            window.close("speech was interrupted");
            assert.equal(window.isOpen(), false);
            assert.deepEqual(clock.pending, []);
            clock.advance(FOLLOW_UP_WINDOW_MS);
            assert.equal(window.isOpen(), false, "it never reopens itself");
            assert.match(logs[1], /closed \(speech was interrupted\)/);
          });

          test("leaving voice mode closes it", () => {
            const { window, clock, logs } = harness();
            window.arm();
            window.close("voice mode stopped");
            assert.equal(window.isOpen(), false);
            clock.advance(FOLLOW_UP_WINDOW_MS);
            assert.equal(window.isOpen(), false);
            assert.equal(logs.filter((line) => line.includes("closed")).length, 1);
          });

          test("closing a window that was never opened is silent", () => {
            const { window, clock, logs } = harness();
            window.close("the next turn started");
            window.close("the next turn started");
            assert.deepEqual(logs, []);
            assert.deepEqual(clock.pending, []);
          });

          test("a stale expiry never touches the window that replaced it", () => {
            const { window, clock } = harness();
            window.arm();
            const first = clock.pending[0];
            window.arm();
            first.run();
            assert.equal(window.isOpen(), true, "the superseded expiry is ignored");
            window.close("speech was interrupted");
            first.run();
            assert.equal(window.isOpen(), false, "a closed window stays closed");
            window.arm();
            assert.equal(window.isOpen(), true, "a later reply opens a fresh window");
          });

          test("a configured window and an unusable one", () => {
            const short = harness({ windowMs: 500 });
            short.window.arm();
            assert.equal(short.clock.pending[0].ms, 500);
            short.clock.advance(500);
            assert.equal(short.window.isOpen(), false);

            const fallback = harness({ windowMs: Number.NaN });
            fallback.window.arm();
            assert.equal(fallback.clock.pending[0].ms, FOLLOW_UP_WINDOW_MS);
          });
        '';

        # Test for extra-extensions.nix's picrophoneVoiceConfig: the on-disk shapes
        # a session can meet -- a file written before `tts.system` and `wake`
        # existed, one the agent edited, and one the schema would have rejected.
        picrophoneVoiceConfigTest = ''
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
        '';

        # Test for extra-extensions.nix's picrophoneTtsDiagnostics: a fake child and
        # an explicit timeout, so nothing spawns or waits on a real process.
        picrophoneTtsDiagnosticsTest = ''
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
        '';

        # Test for extra-extensions.nix's picrophoneTtsPlayback: a fake clock and a
        # fake socket, so nothing opens a connection or starts a process.
        picrophoneTtsPlaybackTest = ''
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
        '';

        fixtureChecks = {
          # approval-helper's build runs `go test ./...`; this named check keeps
          # that tested derivation in the aggregate.
          approval-helper-tests = self.packages.${system}.approval-helper;

          # Same for the voice launch helper's behavioural tests (token auth,
          # socket ownership/symlink handling, option and app pins).
          voice-launch-helper-tests = self.packages.${system}.voice-launch-helper;

          gen-profile-self-test =
            pkgs.runCommand "gen-profile-self-test"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.jq
                ];
              }
              ''
                set -eu
                mkdir -p work/home work/tmp
                export HOME="$PWD/work/home"
                export TMPDIR="$PWD/work/tmp"
                bash ${./scripts/gen-profile.sh} --self-test
                touch $out
              '';

          # The work persona's launch profile, resolved the way nono resolves it.
          # gen-profile.sh composes the per-launch grants onto
          # profiles/work.base.json, which carries only the work persona's own
          # additions and names the shared base (profiles/common.base.json,
          # installed beside it as pi-sandbox-common.json exactly as
          # start-agent.sh does before `nono run`). Every security-relevant
          # assertion below therefore runs on `nono profile show --json` output,
          # not on the file: an inheritance mistake -- or a nono release that
          # changes merge semantics -- has to fail here rather than at somebody's
          # launch. The pinned values are the ones the single-file profile of
          # before this consolidation resolved to.
          #
          # A build host can only resolve its own platform, so the macOS-gated
          # entries are asserted on a Darwin build and their Linux counterparts
          # on a Linux build; both variants' `when` predicates are pinned in the
          # file-level `profile-inheritance` check.
          work-profile =
            pkgs.runCommand "work-profile-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnugrep
                  pkgs.jq
                  pkgsUnstable.nono
                ];
              }
              ''
                set -eu
                mkdir -p work/home work/tmp work/stage
                export HOME="$PWD/work/home"
                export TMPDIR="$PWD/work/tmp"
                export NONO_NO_UPDATE_CHECK=1
                export NONO_NO_PACK_UPDATE_HINTS=1
                unset XDG_CONFIG_HOME || true

                fail() {
                  echo "work-profile-check FAIL: $*" >&2
                  exit 1
                }

                url="http://127.0.0.1:65535/work-profile-check-token"
                stage="$PWD/work/stage"
                profile="$stage/profile.json"
                bash ${./scripts/gen-profile.sh} \
                  --base ${./profiles/work.base.json} \
                  --out "$profile" \
                  --webhook-url "$url" \
                  --workdir "$PWD/work/workdir" \
                  --os darwin

                # What start-agent.sh puts there before `nono run`: nono resolves
                # the launch profile's `extends` base relative to the launch
                # profile's own directory.
                cp ${./profiles/common.base.json} "$stage/pi-sandbox-common.json"
                companion="$stage/pi-sandbox-common.json"

                jq empty "$profile" || fail "generated profile is not valid JSON"

                resolved="$PWD/work/resolved.json"
                nono --silent profile show --json "$profile" >"$resolved" ||
                  fail "nono could not resolve the generated work profile (is pi-sandbox-common.json beside it?)"
                default_resolved="$PWD/work/resolved-default.json"
                nono --silent profile show --json default >"$default_resolved" ||
                  fail "nono could not resolve its own built-in 'default' profile"

                case "$(uname -s)" in
                Darwin)
                  want_groups='["git_config","node_runtime","unlink_protection","user_caches_macos"]'
                  want_bind='["/tmp/picrophone"]'
                  ;;
                Linux)
                  want_groups='["git_config","linux_sysfs_read","node_runtime","unlink_protection","user_caches_linux"]'
                  want_bind='[]'
                  ;;
                *)
                  fail "unsupported build platform: $(uname -s)"
                  ;;
                esac

                # 1. The chain this design rests on: the work file adds only its
                #    own reach and names the shared base, which itself still
                #    extends nono's built-in `default`.
                jq -e '.extends == ["pi-sandbox-common"]' "$profile" >/dev/null ||
                  fail "profiles/work.base.json no longer extends the shared pi-sandbox-common base by name"
                jq -e '.extends == "default"' "$companion" >/dev/null ||
                  fail "profiles/common.base.json no longer extends nono's built-in 'default' profile"
                jq -e --slurpfile d "$default_resolved" \
                  '($d[0].groups.include - .groups.include) | length == 0' "$resolved" >/dev/null ||
                  fail "the resolved work profile has lost a group nono's built-in 'default' profile provides"
                got_groups="$(jq -c --slurpfile d "$default_resolved" '.groups.include - $d[0].groups.include | sort' "$resolved")"
                [ "$got_groups" = "$want_groups" ] ||
                  fail "the resolved work profile's own group additions are $got_groups, expected $want_groups"

                sb='.command_policies.commands.nix.from.session.sandbox'
                cmds='.command_policies.commands'

                # 2. The sandbox shape both personas share (it arrives through the
                #    base): isolated signals, no capability elevation, a read-write
                #    workdir, an allow-list-only filesystem (never a deny list),
                #    and /tmp plus this launch's workdir as the only read-write
                #    grants.
                jq -e '.security.signal_mode == "isolated" and .security.capability_elevation == false' "$resolved" >/dev/null ||
                  fail "the resolved work profile no longer isolates signals or still allows capability elevation"
                jq -e '.workdir.access == "readwrite"' "$resolved" >/dev/null ||
                  fail "the resolved work profile's workdir is not read-write"
                jq -e '(.filesystem.deny | length) == 0' "$resolved" >/dev/null ||
                  fail "the resolved work profile now carries filesystem.deny entries (both profiles stay allow-list shaped)"
                jq -e --arg wd "$PWD/work/workdir" '(.filesystem.allow | sort) == (["/tmp", $wd] | sort)' "$resolved" >/dev/null ||
                  fail "the resolved work profile's read-write grants are not exactly /tmp plus this launch's workdir"
                jq -e '(.filesystem.read | length) == 0' "$resolved" >/dev/null ||
                  fail "the resolved work profile grants read paths this launch never asked for"

                # 3. picrophone's voice socket is the ONLY place bind is granted,
                #    and only for DIRECT children of one directory, on macOS
                #    (seatbelt treats unix-socket bind as a network operation);
                #    the Nix daemon socket is the only connect grant.
                jq -e --argjson want "$want_bind" '.filesystem.unix_socket_dir_bind == $want' "$resolved" >/dev/null ||
                  fail "the resolved work profile's unix_socket_dir_bind is not the single macOS-gated /tmp/picrophone direct-child directory ($want_bind)"
                jq -e '((.filesystem.unix_socket_dir + .filesystem.unix_socket_subtree + .filesystem.unix_socket_subtree_bind) | length) == 0' "$resolved" >/dev/null ||
                  fail "the resolved work profile grants a Unix socket directory/subtree range wider than direct children of /tmp/picrophone"
                jq -e '.filesystem.unix_socket == ["/nix/var/nix/daemon-socket/socket"]' "$resolved" >/dev/null ||
                  fail "the resolved work profile's connect-only unix_socket grants are no longer exactly the Nix daemon socket"

                # 4. Egress and rollback: the shared base's hosts plus the work
                #    persona's own, the Kubernetes API port, and the rollback
                #    exclusions.
                want_domains='["192.168.86.40","api.exa.ai","api.github.com","auth.openai.com","big-boi-desktop.lan","bjw-s-labs.github.io","chatgpt.com","codeload.github.com","github.com","nix-community.cachix.org","ollama.com","pi.dev","proxy.golang.org","raw.githubusercontent.com","registry-1.docker.io","valkey.io"]'
                got_domains="$(jq -c '.network.allow_domain | sort' "$resolved")"
                [ "$got_domains" = "$want_domains" ] ||
                  fail "the resolved work profile's allow_domain is $got_domains, expected $want_domains"
                jq -e '.network.open_port == [6443]' "$resolved" >/dev/null ||
                  fail "the resolved work profile no longer opens exactly the Kubernetes API port 6443"
                jq -e '(.rollback.exclude_patterns | sort) == [".next",".pi","__pycache__","node_modules","target"]' "$resolved" >/dev/null ||
                  fail "the resolved work profile's rollback exclude_patterns changed"
                jq -e '.rollback.exclude_globs == ["*.tmp.[0-9]*.[0-9]*"]' "$resolved" >/dev/null ||
                  fail "the resolved work profile's rollback exclude_globs changed"
                jq -e '(.open_urls.allow_origins | sort) == ["https://auth.openai.com","https://github.com"] and .open_urls.allow_localhost == true' "$resolved" >/dev/null ||
                  fail "the resolved work profile's open_urls changed"

                # 5. The six system-mutating commands stay denied from the session
                #    (they arrive through the shared base), and the mediated `nix`
                #    command is the work persona's alone.
                jq -e --argjson want '["darwin-rebuild","home-manager","nix","nix-channel","nix-env","nixos-rebuild","update"]' \
                  "$cmds | keys | sort == \$want" "$resolved" >/dev/null ||
                  fail "the resolved work profile's command policies are not the six deny-only system commands plus the mediated nix command"
                for cmd in update nixos-rebuild darwin-rebuild home-manager nix-env nix-channel; do
                  got="$(jq -r --arg c "$cmd" "$cmds | .[\$c].from.session // \"<missing>\"" "$resolved")"
                  [ "$got" = "deny" ] ||
                    fail "command policy '$cmd' session mode is '$got', expected 'deny'"
                done

                # 6. The mediated `nix` command runs with its own scratch HOME,
                #    never the payload's real pi home.
                got_home="$(jq -r "$sb.environment.set_vars.HOME" "$resolved")"
                [ "$got_home" = "/tmp/pi-nix-home" ] ||
                  fail "nix sandbox HOME is '$got_home', expected '/tmp/pi-nix-home'"

                # 7. Dynamic worktree grants stay LITERAL tokens: nono expands
                #    @git:toplevel/@git:common-dir at mediated-command launch.
                jq -e "$sb.fs_read | index(\"@git:toplevel\") != null" "$resolved" >/dev/null ||
                  fail "@git:toplevel is missing from the nix sandbox fs_read"
                jq -e "$sb.fs_write | index(\"@git:toplevel\") != null" "$resolved" >/dev/null ||
                  fail "@git:toplevel is missing from the nix sandbox fs_write"
                jq -e "$sb.fs_read | index(\"@git:common-dir\") != null" "$resolved" >/dev/null ||
                  fail "@git:common-dir is missing from the nix sandbox fs_read"
                jq -e "$sb.fs_read + $sb.fs_write | map(select(. == \"/var/lib/pi\" or startswith(\"/var/lib/pi/\"))) | length == 0" "$resolved" >/dev/null ||
                  fail "nix sandbox fs_read/fs_write grants /var/lib/pi or a descendant"

                # 8. The nix invocation allow list carries the exact prefix
                #    [--version] that agent-validate's version probe needs.
                jq -e "$cmds.nix.from.session.invocation_policy.allow | map(select(.argv.prefix == [\"--version\"])) | length == 1" "$resolved" >/dev/null ||
                  fail "the nix invocation allow list is missing the exact prefix [\"--version\"]"

                # 9. The per-launch approval webhook (the one substituted token)
                #    stays in the launch profile, and the shared base carries
                #    neither a token-bearing block nor persona-only reach.
                jq -e '[.. | strings | select(contains("__APPROVAL_WEBHOOK_URL__"))] | length == 0' "$profile" >/dev/null ||
                  fail "the __APPROVAL_WEBHOOK_URL__ placeholder was not substituted"
                got_url="$(jq -r '.network.approval_backends.dialog.url' "$profile")"
                [ "$got_url" = "$url" ] ||
                  fail "approval webhook url is '$got_url', expected '$url'"
                jq -e '.network.approval_defaults.backend == "dialog"' "$profile" >/dev/null ||
                  fail "the launch profile no longer routes approvals to the dialog backend"
                jq -e '(.network.approval_backends == null) and (.environment.set_vars.HOME == null) and (.filesystem.unix_socket == null) and (.network.open_port == null) and ((.command_policies.commands | keys) == ["darwin-rebuild","home-manager","nix-channel","nix-env","nixos-rebuild","update"])' "$companion" >/dev/null ||
                  fail "profiles/common.base.json carries a token-bearing block or persona-only reach -- it is the base BOTH personas resolve"

                # 10. Environment allow-list split: the shared names in the base,
                #     the work persona's Go/secret leftovers in its own file, and
                #     no name in both (nono appends and dedupes inherited
                #     allow_vars, so a re-declaration could silently drift).
                got_common_vars="$(jq -c '.environment.allow_vars | sort' "$companion")"
                [ "$got_common_vars" = '["GIT_CONFIG_COUNT","GIT_CONFIG_KEY_*","GIT_CONFIG_VALUE_*","HOME","LANG","LC_*","NIX_SSL_CERT_FILE","NODE_EXTRA_CA_CERTS","PATH","PI_*","SSL_CERT_FILE","TERM","TZ","USER"]' ] ||
                  fail "profiles/common.base.json's environment.allow_vars changed: $got_common_vars"
                got_work_vars="$(jq -c '.environment.allow_vars | sort' "$profile")"
                [ "$got_work_vars" = '["GOCACHE","GOPATH","PI_SANDBOX__SECRET__*"]' ] ||
                  fail "profiles/work.base.json's own environment.allow_vars additions changed: $got_work_vars"

                # 11. The helm config/cache/data locations are exactly the ones
                #     lib-common.sh seeds, so the two halves can never drift apart
                #     and helm never derives them from the sandbox's $HOME. They
                #     live in the shared base: persona-independent, and both
                #     personas carry them.
                export PERSONAL_MONOREPO_LOCATION="$PWD/monorepo"
                . ${./scripts/lib-common.sh}
                for helm_var in HELM_CONFIG_HOME HELM_CACHE_HOME HELM_DATA_HOME HELM_REPOSITORY_CONFIG; do
                  want="''${!helm_var}"
                  [ -n "$want" ] || fail "lib-common.sh does not define $helm_var"
                  got="$(jq -r --arg v "$helm_var" '.environment.set_vars[$v] // "<missing>"' "$companion")"
                  [ "$got" = "$want" ] ||
                    fail "environment.set_vars.$helm_var is '$got', expected '$want' (lib-common.sh's constant)"
                done

                touch $out
              '';

          # lib-common.sh's helm chart-repository seeding, exercised hermetically
          # against a fixture chart tree: repositories.yaml is pinned byte-for-byte.
          # Only the pure derivation runs -- not helm_seed_repositories (the part
          # that writes, as `pi`) -- and nothing touches host state or the network.
          helm-repositories =
            pkgs.runCommand "helm-repositories-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.diffutils
                  pkgs.findutils
                  pkgs.gawk
                ];
              }
              ''
                set -eu
                export PERSONAL_MONOREPO_LOCATION="$PWD/monorepo"
                . ${./scripts/lib-common.sh}

                mkdir -p charts/a charts/b
                cat >charts/a/Chart.lock <<'EOF'
                dependencies:
                - name: common
                  repository: https://bjw-s-labs.github.io/helm-charts/
                  version: 1.5.1
                - name: redis
                  repository: oci://registry-1.docker.io/cloudpirates
                  version: 0.14.0
                - name: k8s-resources-common
                  repository: file://../../lib/k8s-resources-common
                  version: 0.1.0
                digest: sha256:0000000000000000000000000000000000000000000000000000000000000000
                generated: "2025-01-01T00:00:00Z"
                EOF
                cat >charts/b/Chart.lock <<'EOF'
                dependencies:
                - name: common
                  repository: https://bjw-s-labs.github.io/helm-charts
                  version: 1.5.1
                - name: valkey
                  repository: https://valkey.io/valkey-helm/
                  version: 0.9.3
                digest: sha256:0000000000000000000000000000000000000000000000000000000000000000
                generated: "2025-01-01T00:00:00Z"
                EOF

                helm_repositories_yaml "$PWD/charts" >actual.yaml
                cat >expected.yaml <<'EOF'
                apiVersion: ""
                generated: "1970-01-01T00:00:00Z"
                repositories:
                - name: bjw-s-labs-github-io-helm-charts
                  url: https://bjw-s-labs.github.io/helm-charts/
                - name: valkey-io-valkey-helm
                  url: https://valkey.io/valkey-helm/
                EOF
                if ! diff -u expected.yaml actual.yaml; then
                  echo "helm-repositories-check FAIL: derived repositories.yaml differs from expected (see diff above)" >&2
                  exit 1
                fi

                helm_repositories_yaml "$PWD/no-such-chart-tree" >empty.yaml
                cat >empty-expected.yaml <<'EOF'
                apiVersion: ""
                generated: "1970-01-01T00:00:00Z"
                repositories: []
                EOF
                if ! diff -u empty-expected.yaml empty.yaml; then
                  echo "helm-repositories-check FAIL: a chart tree with no Chart.lock must derive an empty repositories document (see diff above)" >&2
                  exit 1
                fi

                touch $out
              '';

          # The message inbox extension (config/agent/extensions/message-inbox).
          # Its logic is plain .mjs, so `node --test` drives it without a
          # TypeScript toolchain; index.ts is then asserted to be wired to the
          # payload the tests ran.
          message-inbox =
            pkgs.runCommand "message-inbox-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                inbox = ./config/agent/extensions/message-inbox/inbox.mjs;
                inboxTest = ./tests/message-inbox.test.mjs;
                index = ./config/agent/extensions/message-inbox/index.ts;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "message-inbox-check FAIL: $*" >&2
                  exit 1
                }

                cp "$inbox" "$work/inbox.mjs"
                cp "$inboxTest" "$work/message-inbox.test.mjs"

                log="$work/test.log"
                if ! (cd "$work" && node --test message-inbox.test.mjs) >"$log" 2>&1; then
                  # Counters first, then one line per failure.
                  grep -E '^[[:space:]]*(ℹ|# )' "$log" | head -8 || true
                  awk '
                    /^(✖|not ok)/ && !/failing tests/ { name = $0 }
                    /AssertionError|Error:|ERR_/ { if (name != "") { print name " :: " $0; name = "" } }
                  ' "$log" | head -20 || true
                  fail "the message-inbox tests failed"
                fi

                # The shipped extension imports the payload the tests ran.
                grep -Fq 'from "./inbox.mjs"' "$index" ||
                  fail "index.ts no longer imports ./inbox.mjs"
                grep -Fq 'directory: INBOX_DIRECTORY' "$index" ||
                  fail "index.ts no longer watches the fixed inbox directory"
                grep -Fq 'pi.sendMessage(message, DELIVERY)' "$index" ||
                  fail "index.ts no longer delivers inbox messages with DELIVERY"
                grep -Fq 'pi.on("session_start"' "$index" ||
                  fail "index.ts no longer initializes the inbox on session_start"
                grep -Fq 'inbox?.stop();' "$index" ||
                  fail "index.ts no longer closes the watcher on session_shutdown"

                # Inbox messages are custom messages: never user input.
                if grep -Fq 'sendUserMessage' "$index"; then
                  fail "index.ts delivers inbox messages as user input"
                fi

                touch $out
              '';

          # A REAL profile generated from profiles/dm.base.json through
          # scripts/gen-profile.sh, resolved the way nono resolves it: that file
          # adds only the DM persona's own reach and names the shared base
          # (profiles/common.base.json, installed beside it as
          # pi-sandbox-common.json, exactly as start-agent.sh does). The DM
          # (Pathfinder 2e) profile deliberately has LESS access than work, and
          # these assertions pin the reductions WHERE THEY WOULD LEAK -- the
          # resolved profile -- so a grant added to the shared base (which both
          # personas inherit) cannot silently widen this one: no Nix daemon
          # socket, no mediated `nix` policy, only the six deny-only system
          # commands, PF2 egress instead of the work allowlist, no Kubernetes
          # open_port, and no Go toolchain environment. The pinned values are the
          # ones the single-file profile of before this consolidation resolved
          # to.
          #
          # What it can NOT assert: the DM config tree (config/agent-dm/) is laid
          # down by the launcher, not gen-profile.sh.
          dm-profile =
            pkgs.runCommand "dm-profile-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.jq
                  pkgsUnstable.nono
                ];
              }
              ''
                set -eu
                mkdir -p work/home work/tmp work/stage
                export HOME="$PWD/work/home"
                export TMPDIR="$PWD/work/tmp"
                export NONO_NO_UPDATE_CHECK=1
                export NONO_NO_PACK_UPDATE_HINTS=1
                unset XDG_CONFIG_HOME || true

                fail() {
                  echo "dm-profile-check FAIL: $*" >&2
                  exit 1
                }

                webhook_url="http://127.0.0.1:65535/dm-profile-check-token"
                stage="$PWD/work/stage"
                profile="$stage/profile.json"
                bash ${./scripts/gen-profile.sh} \
                  --base ${./profiles/dm.base.json} \
                  --out "$profile" \
                  --webhook-url "$webhook_url" \
                  --workdir "$PWD/work/workdir" \
                  --os darwin

                cp ${./profiles/common.base.json} "$stage/pi-sandbox-common.json"
                companion="$stage/pi-sandbox-common.json"

                jq empty "$profile" || fail "generated profile is not valid JSON"

                resolved="$PWD/work/resolved.json"
                nono --silent profile show --json "$profile" >"$resolved" ||
                  fail "nono could not resolve the generated DM profile (is pi-sandbox-common.json beside it?)"
                default_resolved="$PWD/work/resolved-default.json"
                nono --silent profile show --json default >"$default_resolved" ||
                  fail "nono could not resolve its own built-in 'default' profile"

                case "$(uname -s)" in
                Darwin)
                  want_groups='["node_runtime","unlink_protection","user_caches_macos"]'
                  want_bind='["/tmp/picrophone"]'
                  ;;
                Linux)
                  want_groups='["linux_sysfs_read","node_runtime","unlink_protection","user_caches_linux"]'
                  want_bind='[]'
                  ;;
                *)
                  fail "unsupported build platform: $(uname -s)"
                  ;;
                esac

                # 1. Same chain, minus the work persona's group: the DM profile's
                #    own additions are the shared base's, and `git_config` is
                #    deliberately absent (a campaign folder is not a repository).
                jq -e '.extends == ["pi-sandbox-common"]' "$profile" >/dev/null ||
                  fail "profiles/dm.base.json no longer extends the shared pi-sandbox-common base by name"
                jq -e --slurpfile d "$default_resolved" \
                  '($d[0].groups.include - .groups.include) | length == 0' "$resolved" >/dev/null ||
                  fail "the resolved DM profile has lost a group nono's built-in 'default' profile provides"
                got_groups="$(jq -c --slurpfile d "$default_resolved" '.groups.include - $d[0].groups.include | sort' "$resolved")"
                [ "$got_groups" = "$want_groups" ] ||
                  fail "the resolved DM profile's own group additions are $got_groups, expected $want_groups (no git_config for this persona)"

                cmds='.command_policies.commands'

                # 2. No Nix daemon access at all, and the one socket grant the
                #    persona carries is picrophone's voice socket: bind/connect on
                #    DIRECT children of a single macOS directory, with no wider
                #    range.
                jq -e '(.filesystem.unix_socket | length) == 0' "$resolved" >/dev/null ||
                  fail "the resolved DM profile still grants filesystem.unix_socket (connect) access"
                jq -e --argjson want "$want_bind" '.filesystem.unix_socket_dir_bind == $want' "$resolved" >/dev/null ||
                  fail "the resolved DM profile's Unix socket grant is not the single macOS-gated /tmp/picrophone direct-child directory ($want_bind)"
                jq -e '((.filesystem.unix_socket_dir + .filesystem.unix_socket_subtree + .filesystem.unix_socket_subtree_bind) | length) == 0' "$resolved" >/dev/null ||
                  fail "the resolved DM profile grants a Unix socket directory/subtree range wider than direct children of /tmp/picrophone"

                # 3. Exactly the six system-mutating commands, each deny-only (the
                #    same shape as work), and NO mediated `nix` command policy --
                #    which must not arrive by inheritance.
                jq -e --argjson want '["darwin-rebuild","home-manager","nix-channel","nix-env","nixos-rebuild","update"]' \
                  "$cmds | keys | sort == \$want" "$resolved" >/dev/null ||
                  fail "the resolved DM profile's command policies are not exactly the six deny-only system commands"
                jq -e "$cmds | has(\"nix\") | not" "$resolved" >/dev/null ||
                  fail "the resolved DM profile carries a mediated 'nix' command policy"
                for cmd in update nixos-rebuild darwin-rebuild home-manager nix-env nix-channel; do
                  got="$(jq -r --arg c "$cmd" "$cmds | .[\$c].from.session // \"<missing>\"" "$resolved")"
                  [ "$got" = "deny" ] ||
                    fail "command policy '$cmd' session mode is '$got', expected 'deny'"
                done

                # 4. Egress is the PF2 reference sites plus the shared base's
                #    model/search/helm/LAN hosts -- and nothing the work persona
                #    alone is entitled to.
                want_domains='["192.168.86.40","2e.aonprd.com","aonprd.com","api.exa.ai","auth.openai.com","big-boi-desktop.lan","bjw-s-labs.github.io","chatgpt.com","ollama.com","paizo.com","pi.dev","registry-1.docker.io","valkey.io"]'
                got_domains="$(jq -c '.network.allow_domain | sort' "$resolved")"
                [ "$got_domains" = "$want_domains" ] ||
                  fail "the resolved DM profile's allow_domain is $got_domains, expected $want_domains"
                for host in github.com proxy.golang.org nix-community.cachix.org; do
                  jq -e --arg h "$host" '(.network.allow_domain // []) | index($h) == null' "$resolved" >/dev/null ||
                    fail "the resolved DM profile's allow_domain still lists $host"
                done

                # 5. No Kubernetes API-server port grant, which must not arrive by
                #    inheritance.
                jq -e '(.network.open_port | length) == 0' "$resolved" >/dev/null ||
                  fail "the resolved DM profile grants an open_port (the work persona's 6443 must not leak in)"

                # 6. The rest of the shared shape is identical to work's: isolated
                #    signals, no capability elevation, a read-write workdir, an
                #    allow-list-only filesystem, and the same rollback exclusions.
                jq -e '.security.signal_mode == "isolated" and .security.capability_elevation == false' "$resolved" >/dev/null ||
                  fail "the resolved DM profile no longer isolates signals or still allows capability elevation"
                jq -e '.workdir.access == "readwrite"' "$resolved" >/dev/null ||
                  fail "the resolved DM profile's workdir is not read-write"
                jq -e '(.filesystem.deny | length) == 0' "$resolved" >/dev/null ||
                  fail "the resolved DM profile now carries filesystem.deny entries (both profiles stay allow-list shaped)"
                jq -e --arg wd "$PWD/work/workdir" '(.filesystem.allow | sort) == (["/tmp", $wd] | sort)' "$resolved" >/dev/null ||
                  fail "the resolved DM profile's read-write grants are not exactly /tmp plus this launch's workdir"
                jq -e '(.rollback.exclude_patterns | sort) == [".next",".pi","__pycache__","node_modules","target"]' "$resolved" >/dev/null ||
                  fail "the resolved DM profile's rollback exclusions changed"
                jq -e '.open_urls.allow_origins == ["https://auth.openai.com"] and .open_urls.allow_localhost == true' "$resolved" >/dev/null ||
                  fail "the resolved DM profile's open_urls changed (auth.openai.com plus localhost only)"

                # 7. Environment: this persona declares NO names of its own -- every
                #    allow-listed variable, GIT_CONFIG_* and PI_* included, comes from
                #    the shared base -- and no GO* entry exists anywhere.
                jq -e '(.environment == null) or (.environment.allow_vars == null)' "$profile" >/dev/null ||
                  fail "profiles/dm.base.json now declares its own environment.allow_vars instead of inheriting the shared base's"
                jq -e '[.environment.allow_vars[] | select(startswith("GO"))] | length == 0' "$companion" >/dev/null ||
                  fail "the shared base's environment.allow_vars carries a GO* entry (no persona gets one from the base)"

                # 8. The approval webhook placeholder was substituted everywhere,
                #    and the shared base (which nono also reads for this session)
                #    carries no token-bearing block.
                jq -e '[.. | strings | select(contains("__APPROVAL_WEBHOOK_URL__"))] | length == 0' "$profile" >/dev/null ||
                  fail "the __APPROVAL_WEBHOOK_URL__ placeholder was not substituted"
                got_url="$(jq -r '.network.approval_backends.dialog.url' "$profile")"
                [ "$got_url" = "$webhook_url" ] ||
                  fail "approval webhook url is '$got_url', expected '$webhook_url'"
                jq -e '(.network.approval_backends == null) and (.environment.set_vars.HOME == null) and (.network.open_port == null) and (.filesystem.unix_socket == null) and ((.command_policies.commands | keys) == ["darwin-rebuild","home-manager","nix-channel","nix-env","nixos-rebuild","update"])' "$companion" >/dev/null ||
                  fail "profiles/common.base.json carries a token-bearing block or persona-only reach -- it is the base BOTH personas resolve"

                # 9. helm's config/cache/data locations come from the shared,
                #    persona-independent HELM_* set_vars instead of helm's own
                #    $HOME-derived defaults (work-profile ties them to
                #    lib-common.sh's constants).
                for helm_var in HELM_CONFIG_HOME HELM_CACHE_HOME HELM_DATA_HOME HELM_REPOSITORY_CONFIG; do
                  got="$(jq -r --arg v "$helm_var" '.environment.set_vars[$v] // "<missing>"' "$companion")"
                  case "$got" in
                  /tmp/*) ;;
                  *) fail "environment.set_vars.$helm_var is '$got', expected a HELM_* path under /tmp" ;;
                  esac
                done

                touch $out
              '';

          # The wiring and the persona differential of the shared-base split.
          # work-profile and dm-profile pin each persona's RESOLVED profile; this
          # check pins what they cannot: that the shared base is a persona-neutral
          # file, that both launch paths install it where nono resolves it, that
          # both platforms' `when` predicates live in it, that the one inheritance
          # rule no resolved JSON exposes (environment.allow_vars) is still what
          # nono documents, and that the DM persona's effective profile stays a
          # subset of work's on every security-relevant axis -- the "never widen
          # DM" property.
          profile-inheritance =
            pkgs.runCommand "profile-inheritance-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnugrep
                  pkgs.jq
                  pkgsUnstable.nono
                ];
                launcher = ./scripts/start-agent.sh;
                shell = ./scripts/shell.sh;
                commonProfile = ./profiles/common.base.json;
                workProfile = ./profiles/work.base.json;
                dmProfile = ./profiles/dm.base.json;
              }
              ''
                set -eu
                mkdir -p work/home work/tmp work/work work/dm
                export HOME="$PWD/work/home"
                export TMPDIR="$PWD/work/tmp"
                export NONO_NO_UPDATE_CHECK=1
                export NONO_NO_PACK_UPDATE_HINTS=1
                unset XDG_CONFIG_HOME || true

                fail() {
                  echo "profile-inheritance-check FAIL: $*" >&2
                  exit 1
                }

                # 1. One name, three files: both personas extend the shared base
                #    BY NAME (nono resolves such an entry relative to the extending
                #    profile's own directory, as <name>.json; profile names allow
                #    alphanumerics and hyphens only), and both scripts that write a
                #    launch profile agree on that name and source path.
                want_name='pi-sandbox-common'
                for script in "$launcher" "$shell"; do
                  grep -Fq "COMMON_PROFILE_NAME=\"$want_name\"" "$script" ||
                    fail "$(basename "$script") does not define COMMON_PROFILE_NAME=$want_name (the name both persona profiles extend)"
                  grep -Fq 'COMMON_PROFILE="$STACK_DIR/profiles/common.base.json"' "$script" ||
                    fail "$(basename "$script") does not read the shared base from profiles/common.base.json"
                done
                for pair in "work:$workProfile" "dm:$dmProfile"; do
                  persona="''${pair%%:*}"
                  file="''${pair#*:}"
                  [ "$(jq -c '.extends' "$file")" = "[\"$want_name\"]" ] ||
                    fail "profiles/$persona.base.json does not extend exactly [\"$want_name\"]"
                done
                [ "$(jq -r '.extends' "$commonProfile")" = "default" ] ||
                  fail "profiles/common.base.json no longer extends nono's built-in 'default' profile"

                # 2. The shared base is persona-NEUTRAL: no persona-only reach, no
                #    token-bearing block, and no socket connect grant (a grant here
                #    widens BOTH personas).
                jq -e '(.filesystem.unix_socket == null) and (.network.open_port == null) and (.network.approval_backends == null) and (.environment.set_vars.HOME == null)' "$commonProfile" >/dev/null ||
                  fail "profiles/common.base.json carries persona-only reach or a token-bearing block (it is the base BOTH personas resolve)"
                for host in github.com proxy.golang.org nix-community.cachix.org aonprd.com paizo.com; do
                  jq -e --arg h "$host" '(.network.allow_domain // []) | index($h) == null' "$commonProfile" >/dev/null ||
                    fail "profiles/common.base.json allow-lists the persona-only host $host"
                done
                for file in "$workProfile" "$dmProfile"; do
                  jq -e '.filesystem.unix_socket_dir_bind == null' "$file" >/dev/null ||
                    fail "$(basename "$file") re-declares filesystem.unix_socket_dir_bind instead of inheriting the base's single macOS-gated grant"
                done

                # 3. Both platforms' predicates live in the base. A build host can
                #    only resolve its own, so the other variant is pinned here.
                jq -e '.groups.include | index({"name":"user_caches_macos","when":"macos"}) != null' "$commonProfile" >/dev/null ||
                  fail "the shared base no longer includes user_caches_macos gated to macOS"
                jq -e '.groups.include | index({"name":"user_caches_linux","when":"linux"}) != null' "$commonProfile" >/dev/null ||
                  fail "the shared base no longer includes user_caches_linux gated to Linux"
                jq -e '.groups.include | index({"name":"linux_sysfs_read","when":"linux"}) != null' "$commonProfile" >/dev/null ||
                  fail "the shared base no longer includes linux_sysfs_read gated to Linux"
                jq -e '.filesystem.unix_socket_dir_bind == [{"path":"/tmp/picrophone","when":"macos"}]' "$commonProfile" >/dev/null ||
                  fail "the shared base's picrophone bind grant is not the single macOS-gated direct-child directory"

                # 4. Both launch paths install the base beside the launch profile:
                #    the foreground path streams it in as `pi` (write_as_pi, the
                #    invoking user owns the read), the --detached supervisor is
                #    already `pi` and copies it, and shell.sh has the fallback for a
                #    run whose directory holds none.
                [ "$(grep -c -F 'write_as_pi "$COMMON_PROFILE_DST" "$COMMON_PROFILE"' "$launcher")" = 1 ] ||
                  fail "start-agent.sh's foreground path no longer installs the shared base beside the launch profile"
                grep -Fq 'cp "$COMMON_PROFILE" "$COMMON_PROFILE_DST"' "$launcher" ||
                  fail "start-agent.sh's --detached supervisor no longer installs the shared base beside the launch profile"
                grep -Fq 'sudo -u pi test -f "$COMMON_PROFILE_DST"' "$shell" ||
                  fail "shell.sh no longer checks for the shared base before starting a shell session"

                # 5. The one inheritance rule no resolved JSON can show:
                #    profiles/common.base.json carries the shared
                #    environment.allow_vars list, which only works because nono
                #    APPENDS a child's allow_vars to its bases' (and merges set_vars
                #    as a map). `nono profile show` omits environment entirely, so
                #    this fails loudly when a nono bump changes that rule: re-verify
                #    the merge semantics before relaxing it.
                guide="$(nono profile guide)"
                case "$guide" in
                *'appended to base values and deduplicated'*) ;;
                *) fail "nono no longer documents that child allow_vars are appended to base values and deduplicated -- the shared base's environment.allow_vars split relies on it" ;;
                esac
                case "$guide" in
                *'`set_vars` merges as a map'*) ;;
                *) fail "nono no longer documents that set_vars merges as a map -- the shared HELM_* block relies on it" ;;
                esac

                # 6. Resolve both personas exactly the way a launch does
                #    (gen-profile.sh onto the persona file, the shared base beside
                #    it) and pin the differential.
                for pair in "work:$workProfile:$PWD/work/work" "dm:$dmProfile:$PWD/work/dm"; do
                  persona="''${pair%%:*}"
                  rest="''${pair#*:}"
                  file="''${rest%%:*}"
                  dir="''${rest#*:}"
                  bash ${./scripts/gen-profile.sh} \
                    --base "$file" \
                    --out "$dir/profile.json" \
                    --webhook-url "http://127.0.0.1:65535/profile-inheritance-$persona-token" \
                    --workdir "$dir/workdir" \
                    --os darwin >/dev/null
                  cp "$commonProfile" "$dir/$want_name.json"
                  nono --silent profile show --json "$dir/profile.json" >"$dir/resolved.json" ||
                    fail "nono could not resolve the generated $persona profile"
                done
                work_resolved="$PWD/work/work/resolved.json"
                dm_resolved="$PWD/work/dm/resolved.json"

                # 6a. Everything the DM persona inherits is also work's: its only
                #     own egress is the three PF2 hosts, and nothing else may differ
                #     in its favour.
                jq -e --slurpfile w "$work_resolved" \
                  '((.network.allow_domain - ["aonprd.com","2e.aonprd.com","paizo.com"] - $w[0].network.allow_domain) | length) == 0' \
                  "$dm_resolved" >/dev/null ||
                  fail "the DM profile allow-lists a host that is neither a PF2 site nor on the work profile's list (it inherited reach work did not have)"
                jq -e --slurpfile w "$work_resolved" \
                  '(.network.allow_domain - $w[0].network.allow_domain | sort) == ["2e.aonprd.com","aonprd.com","paizo.com"]' \
                  "$dm_resolved" >/dev/null ||
                  fail "the DM profile's own allow_domain additions are not exactly the PF2 reference sites"
                jq -e --slurpfile w "$work_resolved" \
                  '(.open_urls.allow_origins - $w[0].open_urls.allow_origins) | length == 0' \
                  "$dm_resolved" >/dev/null ||
                  fail "the DM profile allows an open_urls origin the work profile does not"

                # 6b. No command, socket or port reach beyond work's: the six
                #     deny-only system commands are inherited identically and the
                #     mediated `nix` command is work's alone.
                jq -e --slurpfile w "$work_resolved" \
                  '.command_policies.commands == ($w[0].command_policies.commands | with_entries(select(.key != "nix")))' \
                  "$dm_resolved" >/dev/null ||
                  fail "the DM profile's command policies are not exactly the work profile's minus the mediated nix command"
                jq -e --slurpfile w "$work_resolved" \
                  '(((.filesystem.unix_socket - $w[0].filesystem.unix_socket) | length) == 0) and (((.network.open_port - $w[0].network.open_port) | length) == 0) and (((.filesystem.unix_socket_dir_bind - $w[0].filesystem.unix_socket_dir_bind) | length) == 0)' \
                  "$dm_resolved" >/dev/null ||
                  fail "the DM profile carries a socket or port grant the work profile does not"

                # 6c. The group set is work's minus git_config, and the shared
                #     shape (security, workdir, rollback) is identical in both.
                jq -e --slurpfile w "$work_resolved" '(.groups.include - $w[0].groups.include) | length == 0' "$dm_resolved" >/dev/null ||
                  fail "the DM profile has a security group the work profile does not"
                jq -e '.groups.include | index("git_config") == null' "$dm_resolved" >/dev/null ||
                  fail "the DM profile now includes git_config (a campaign folder is not a repository)"
                jq -e --slurpfile w "$work_resolved" '.security == $w[0].security and .workdir == $w[0].workdir and .rollback == $w[0].rollback' "$dm_resolved" >/dev/null ||
                  fail "the DM profile's shared sandbox shape (security/workdir/rollback) differs from the work profile's"

                touch $out
              '';

          # picrophone's voice socket needs TWO halves to line up: the profiles
          # grant bind on direct children of one macOS directory, and the launcher
          # must have that same directory existing, pi-owned and mode 0700, before
          # nono starts. Neither profile check runs the launcher, so the cross-check
          # and the directory preparation are exercised here.
          picrophone-socket-dir =
            pkgs.runCommand "picrophone-socket-dir-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnugrep
                  pkgs.jq
                ];
                launcher = ./scripts/start-agent.sh;
                commonProfile = ./profiles/common.base.json;
                workProfile = ./profiles/work.base.json;
                dmProfile = ./profiles/dm.base.json;
              }
              ''
                set -eu

                fail() {
                  echo "picrophone-socket-dir-check FAIL: $*" >&2
                  exit 1
                }

                # 1. One directory, one name: the launcher's constant and the shared
                #    base's grant have to agree. The grant lives in the shared base
                #    (both personas inherit it); neither persona file may re-declare
                #    it, which would widen the one place bind is granted.
                sock_dir="$(awk -F'"' '/^PICROPHONE_SOCKET_DIR=/ { print $2; exit }' "$launcher")"
                case "$sock_dir" in
                  /*) ;;
                  *) fail "could not read PICROPHONE_SOCKET_DIR from start-agent.sh (got '$sock_dir')" ;;
                esac
                [ "$(jq -r '.filesystem.unix_socket_dir_bind[0].path // "<missing>"' "$commonProfile")" = "$sock_dir" ] ||
                  fail "the shared base does not grant unix_socket_dir_bind on '$sock_dir' (the launcher's PICROPHONE_SOCKET_DIR)"
                [ "$(jq -r '.filesystem.unix_socket_dir_bind[0].when // "<missing>"' "$commonProfile")" = "macos" ] ||
                  fail "the shared base's '$sock_dir' socket grant is not gated to macOS"
                for pair in "work:$workProfile" "dm:$dmProfile"; do
                  name="''${pair%%:*}"
                  profile="''${pair#*:}"
                  jq -e '.filesystem.unix_socket_dir_bind == null' "$profile" >/dev/null ||
                    fail "the $name profile re-declares filesystem.unix_socket_dir_bind instead of inheriting the shared base's single macOS-gated grant"
                done

                # 2. The preparation is macOS-gated and runs for whichever persona
                #    launched, since both share one bundle.
                grep -B3 -F 'prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR"' "$launcher" > gate.txt ||
                  fail "start-agent.sh no longer calls prepare_picrophone_socket_dir for \$PICROPHONE_SOCKET_DIR"
                grep -Fq 'Darwin' gate.txt ||
                  fail "prepare_picrophone_socket_dir is no longer gated to macOS"

                # 3. The extracted function runs with `sudo -u pi` reduced to the
                #    command itself (this build user owns every path here).
                awk '/^prepare_picrophone_socket_dir\(\)/ { infn = 1 } infn { print } infn && /^}/ { exit }' "$launcher" > fn.sh
                grep -Fq 'sudo -u pi test -O' fn.sh ||
                  fail "the preparation no longer verifies that 'pi' owns the socket directory (a foreign-owned /tmp dir would let its owner reach the socket)"
                grep -Fq 'chmod 700' fn.sh ||
                  fail "the preparation no longer restricts the socket directory to mode 0700"
                sudo() {
                  while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
                  "$@"
                }
                . ./fn.sh

                # 4. An absent directory is created, owned by 'pi', mode 0700.
                prepare_picrophone_socket_dir "$PWD/work/tmp/picrophone" ||
                  fail "preparing a missing socket directory failed"
                [ -d "$PWD/work/tmp/picrophone" ] || fail "the socket directory was not created"
                [ "$(stat -c '%a' "$PWD/work/tmp/picrophone")" = 700 ] ||
                  fail "socket directory mode is $(stat -c '%a' "$PWD/work/tmp/picrophone"), expected 700"

                # 5. A pre-existing loose directory is tightened, and its
                #    contents (stand-ins for a live socket) are left alone.
                printf 'socket\n' > "$PWD/work/tmp/picrophone/stt-1-2.sock"
                chmod 0755 "$PWD/work/tmp/picrophone"
                prepare_picrophone_socket_dir "$PWD/work/tmp/picrophone" ||
                  fail "re-preparing an existing socket directory failed"
                [ "$(stat -c '%a' "$PWD/work/tmp/picrophone")" = 700 ] ||
                  fail "an existing 0755 socket directory was not tightened to 700"
                [ -f "$PWD/work/tmp/picrophone/stt-1-2.sock" ] ||
                  fail "preparing the socket directory removed its contents"

                touch $out
              '';

          # The other half of that directory: Picrophone.app runs OUTSIDE the
          # sandbox, so the pi-owned 0700 directory also has to let the invoking
          # user through -- exactly two macOS ACL entries, granted only for a voice
          # launch, kept across sessions, idempotent, never widened. macOS's own ACL
          # engine is unavailable to this build, so the launcher's two ACL
          # primitives (/bin/ls listing, /bin/chmod mutation) are replaced with a
          # simulated entry list and the launcher's REAL decision logic runs.
          picrophone-socket-acl =
            pkgs.runCommand "picrophone-socket-acl-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnugrep
                ];
                launcher = ./scripts/start-agent.sh;
                common = ./scripts/lib-common.sh;
                stop = ./scripts/stop.sh;
                shell = ./scripts/shell.sh;
              }
              ''
                set -eu

                fail() {
                  echo "picrophone-socket-acl-check FAIL: $*" >&2
                  exit 1
                }

                work="$PWD/work"
                mkdir -p "$work/sock" "$work/acl"
                acl_file="$work/acl/entries"
                acl_ops="$work/acl/ops"
                invoker="$(id -un)"
                : > "$acl_file"
                : > "$acl_ops"

                # Every function the preparation path is made of, extracted from
                # the launcher by name (so none of them can be dropped without its
                # extraction coming up empty) and sourced in definition order.
                for fn in \
                  picrophone_socket_dir_acl \
                  picrophone_socket_dir_acl_list \
                  picrophone_socket_dir_acl_normalize \
                  picrophone_socket_dir_acl_specs \
                  picrophone_socket_dir_acl_desired \
                  picrophone_socket_dir_acl_current \
                  picrophone_socket_dir_acl_strip \
                  picrophone_socket_dir_acl_apply \
                  picrophone_socket_dir_acl_conflict \
                  prepare_picrophone_socket_dir
                do
                  awk -v name="$fn" 'index($0, name "()") == 1 { infn = 1 } infn { print } infn && /^}/ { exit }' \
                    "$launcher" > "$work/acl/$fn.sh"
                  [ -s "$work/acl/$fn.sh" ] || fail "start-agent.sh no longer defines $fn"
                  . "$work/acl/$fn.sh"
                done
                grep -Fq '/bin/ls -lde' "$work/acl/picrophone_socket_dir_acl_list.sh" ||
                  fail "ACL inspection no longer uses /bin/ls -lde (GNU ls has no ACL view in that format)"
                grep -Fq '/bin/chmod' "$work/acl/picrophone_socket_dir_acl.sh" ||
                  fail "ACL mutation no longer uses /bin/chmod (GNU chmod has no -a/+a)"
                grep -Fq 'sudo -u pi' "$work/acl/picrophone_socket_dir_acl.sh" ||
                  fail "ACL mutation no longer runs as 'pi' -- the directory's owner is the only identity that can rewrite its ACL without root"

                # A simulated macOS ACL store: one "<principal> <allow|deny>
                # <perms>" line per entry, in index order. The listing prints it in
                # /bin/ls -lde's own " N: ..." shape; the mutation replays the
                # launcher's own chmod operations against it and records each one.
                picrophone_socket_dir_acl_list() {
                  awk '{ printf " %d: %s\n", NR - 1, $0 }' "$acl_file"
                }
                picrophone_socket_dir_acl() {
                  printf '%s %s\n' "$1" "$2" >> "$acl_ops"
                  case "$1" in
                  "+a")
                    printf '%s\n' "$2" >> "$acl_file"
                    ;;
                  "-a#")
                    awk -v drop="$2" 'NR - 1 != drop' "$acl_file" > "$acl_file.new"
                    mv "$acl_file.new" "$acl_file"
                    ;;
                  *)
                    fail "unexpected ACL operation: $1 $2"
                    ;;
                  esac
                }
                sudo() {
                  while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
                  if [ "$1" = "test" ] && [ "$2" = "-O" ] && [ "''${foreign:-0}" = "1" ]; then
                    return 1
                  fi
                  "$@"
                }
                reset_acl() {
                  printf '%s\n' "$@" > "$acl_file"
                  : > "$acl_ops"
                }
                invoker_entries() {
                  grep -Fc "user:$invoker " "$acl_file" || true
                }

                # 1. A voice launch grants exactly two entries for the invoking
                #    user -- search on the directory, and write inherited by its
                #    children -- and leaves another principal's entries alone.
                reset_acl "user:pi allow read" "group:staff deny delete"
                prepare_picrophone_socket_dir "$work/sock" 1 ||
                  fail "preparing the socket directory for a voice launch failed"
                [ "$(invoker_entries)" = 2 ] ||
                  fail "the voice launch left $(invoker_entries) entry/entries for $invoker, expected exactly 2"
                grep -Fxq "user:$invoker allow search" "$acl_file" ||
                  fail "the invoking user's 'allow search' entry on the socket directory is missing"
                grep -Fxq "user:$invoker allow write,file_inherit,only_inherit" "$acl_file" ||
                  fail "the invoking user's 'allow write,file_inherit,only_inherit' entry is missing"
                grep -Fxq "user:pi allow read" "$acl_file" || fail "an unrelated entry for pi was dropped"
                grep -Fxq "group:staff deny delete" "$acl_file" || fail "an unrelated deny entry was dropped"
                [ "$(stat -c '%a' "$work/sock")" = 700 ] || fail "the socket directory is no longer mode 0700"

                # 2. A repeat launch changes nothing at all: no duplicate entries
                #    and no chmod issued.
                : > "$acl_ops"
                prepare_picrophone_socket_dir "$work/sock" 1 ||
                  fail "a second voice launch over an already-granted directory failed"
                if [ -s "$acl_ops" ]; then
                  fail "a repeat voice launch re-applied ACL changes: $(cat "$acl_ops")"
                fi
                [ "$(invoker_entries)" = 2 ] ||
                  fail "a repeat voice launch duplicated the invoking user's entries ($(invoker_entries))"

                # 3. A stale, wider entry for the invoking user is replaced rather
                #    than kept alongside the two approved ones.
                reset_acl "user:pi allow read" "user:$invoker allow read,write,file_inherit"
                prepare_picrophone_socket_dir "$work/sock" 1 ||
                  fail "replacing a stale entry for the invoking user failed"
                [ "$(invoker_entries)" = 2 ] ||
                  fail "a stale entry for $invoker survived alongside the approved ones ($(invoker_entries) entries)"
                grep -Fxq "user:$invoker allow search" "$acl_file" ||
                  fail "the stale entry's replacement is missing 'allow search'"
                grep -Fxq "user:$invoker allow write,file_inherit,only_inherit" "$acl_file" ||
                  fail "the stale entry's replacement is missing the inheriting write"
                if grep -Fq 'allow read,write,file_inherit' "$acl_file"; then
                  fail "the stale wider entry for $invoker is still present"
                fi

                # 4. A launch WITHOUT --voice neither adds nor removes anything, so
                #    a concurrent voice session keeps the socket it is serving.
                : > "$acl_ops"
                prepare_picrophone_socket_dir "$work/sock" 0 ||
                  fail "a launch without --voice failed on a granted directory"
                if [ -s "$acl_ops" ]; then
                  fail "a non-voice launch touched the socket directory's ACLs: $(cat "$acl_ops")"
                fi
                [ "$(invoker_entries)" = 2 ] ||
                  fail "a non-voice launch changed the invoking user's entries ($(invoker_entries))"
                rm -rf "$work/plain"
                mkdir -p "$work/plain"
                : > "$acl_file"
                : > "$acl_ops"
                prepare_picrophone_socket_dir "$work/plain" 0 ||
                  fail "a launch without --voice failed on a fresh directory"
                if [ -s "$acl_ops" ] || [ -s "$acl_file" ]; then
                  fail "a non-voice launch invented ACL entries: $(cat "$acl_ops")"
                fi

                # 5. Another principal's entry reaching the directory or its future
                #    children is refused and nothing is modified: hard failure for a
                #    voice launch, warning-and-continue otherwise.
                for unsafe in \
                  "user:everyone allow read,search" \
                  "user:everyone allow write,file_inherit,only_inherit" \
                  "group:staff allow add_file,add_subdirectory"
                do
                  reset_acl "user:pi allow read" "$unsafe"
                  before="$(cat "$acl_file")"
                  if prepare_picrophone_socket_dir "$work/sock" 1 2>"$work/acl/err"; then
                    fail "a voice launch accepted an unsafe entry ('$unsafe')"
                  fi
                  grep -Fq -- "$unsafe" "$work/acl/err" ||
                    fail "the refusal does not quote the offending entry ('$unsafe'): $(cat "$work/acl/err")"
                  [ "$(cat "$acl_file")" = "$before" ] ||
                    fail "an unsafe entry ('$unsafe') was modified instead of refused"
                  if [ -s "$acl_ops" ]; then
                    fail "an unsafe entry ('$unsafe') was chmod'd instead of refused: $(cat "$acl_ops")"
                  fi
                  reset_acl "user:pi allow read" "$unsafe"
                  prepare_picrophone_socket_dir "$work/sock" 0 2>/dev/null ||
                    fail "a launch without --voice stopped on an unsafe entry ('$unsafe')"
                  if [ -s "$acl_ops" ]; then
                    fail "a non-voice launch chmod'd an unsafe entry ('$unsafe')"
                  fi
                done

                # 6. A deny entry grants nothing, so it is not a conflict.
                reset_acl "user:everyone deny delete"
                prepare_picrophone_socket_dir "$work/sock" 1 ||
                  fail "a deny entry for everyone was treated as an unsafe grant"
                grep -Fxq "user:everyone deny delete" "$acl_file" ||
                  fail "the deny entry for everyone was dropped"
                [ "$(invoker_entries)" = 2 ] ||
                  fail "the voice launch did not grant the two entries alongside a deny entry"

                # 7. A directory that is not pi-owned is left alone, and a symlink at
                #    that path is never followed.
                before="$(cat "$acl_file")"
                if foreign=1 prepare_picrophone_socket_dir "$work/sock" 1 2>"$work/acl/err"; then
                  fail "a voice launch accepted a socket directory that is not owned by 'pi'"
                fi
                grep -Fq "not owned by 'pi'" "$work/acl/err" ||
                  fail "the refusal no longer explains that the directory is not owned by 'pi'"
                foreign=1 prepare_picrophone_socket_dir "$work/sock" 0 2>/dev/null ||
                  fail "a launch without --voice stopped on a foreign-owned directory"
                [ "$(cat "$acl_file")" = "$before" ] ||
                  fail "a foreign-owned socket directory had its ACLs changed"

                ln -s "$work/sock" "$work/sock-link"
                if prepare_picrophone_socket_dir "$work/sock-link" 1 2>"$work/acl/err"; then
                  fail "a voice launch followed a symlinked socket directory"
                fi
                grep -Fq 'symlink' "$work/acl/err" ||
                  fail "the symlink refusal does not say the path is a symlink"
                [ "$(cat "$acl_file")" = "$before" ] ||
                  fail "a symlinked socket directory had its ACLs changed"

                # 8. Persistence: no shutdown path -- the release/stop wrappers or
                #    the shared library they use -- even knows the directory's name.
                [ "$(grep -Fc 'picrophone_socket_dir_acl_apply "' "$launcher")" = 1 ] ||
                  fail "the ACL grant is applied from somewhere other than prepare_picrophone_socket_dir"
                for other in "$common" "$stop" "$shell"; do
                  if grep -Fq 'PICROPHONE_SOCKET_DIR' "$other"; then
                    fail "$(basename "$other") references PICROPHONE_SOCKET_DIR, so a shutdown path can reach the socket directory's ACLs"
                  fi
                done
                grep -Fq 'prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR" "$VOICE_FLAG"' "$launcher" ||
                  fail "the socket directory is no longer prepared with this launch's --voice state, so a non-voice launch could grant (or remove) the entries"
                grep -A2 -F 'prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR" "$VOICE_FLAG"' "$launcher" |
                  grep -Fq 'exit 1' ||
                  fail "the launcher no longer stops when a voice launch cannot prepare the socket directory safely"

                touch $out
              '';

          # --voice is the launcher's ONLY path to picrophone's voice input: the
          # sandbox gets NO LaunchServices access, the host-side helper launches the
          # app instead. --dry-run prints the resolved command without running
          # sudo/nono/the helpers, so the real launcher runs for the default, enabled
          # and refused cases, with `uname` shimmed so BOTH platform branches are
          # covered. The helper's launch path sits after the dry-run exit, so that
          # half is pinned at the source level.
          voice-flag =
            pkgs.runCommand "voice-flag-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.git
                  pkgs.gnugrep
                ];
              }
              ''
                set -eu

                fail() {
                  echo "voice-flag-check FAIL: $*" >&2
                  exit 1
                }

                launcher=${./scripts/start-agent.sh}
                shell_sh=${./scripts/shell.sh}
                common_sh=${./scripts/lib-common.sh}
                work_profile=${./profiles/work.base.json}
                dm_profile=${./profiles/dm.base.json}
                common_profile=${./profiles/common.base.json}
                stack=${./.}
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp" "$work/bin" "$work/repo" "$work/mono/nix"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                # A stand-in monorepo root: the launcher sources lib-common.sh from
                # $PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack/scripts.
                ln -s "$stack" "$work/mono/nix/agentic-ai-stack"
                export PERSONAL_MONOREPO_LOCATION="$work/mono"

                # Stub tool paths: resolve_stack_bin only needs absolute, resolvable
                # paths, and --dry-run invokes none of them.
                for tool in nono pi jq approval-helper voice-launch-helper; do
                  printf '#!/bin/sh\nexit 1\n' > "$work/bin/$tool"
                  chmod +x "$work/bin/$tool"
                done
                export PI_STACK_NONO_BIN="$work/bin/nono"
                export PI_STACK_PI_BIN="$work/bin/pi"
                export PI_STACK_JQ_BIN="$work/bin/jq"
                export PI_STACK_APPROVAL_HELPER_BIN="$work/bin/approval-helper"
                export PI_STACK_VOICE_LAUNCH_HELPER_BIN="$work/bin/voice-launch-helper"
                printf 'ca\n' > "$work/ca-bundle.pem"
                export PI_STACK_CA_BUNDLE="$work/ca-bundle.pem"

                # --dry-run still resolves the workdir's git author identity (the work
                # profile hard-fails without one), so the workdir is a repository
                # that carries it.
                git -C "$work/repo" init -q
                git -C "$work/repo" config user.name "Voice Flag Check"
                git -C "$work/repo" config user.email "check@example.invalid"
                cd "$work/repo"

                # Per-platform `uname` shims. The shebang is this flake's own bash
                # rather than /bin/sh, which a sandboxed Linux build need not have.
                for pair in linux:Linux darwin:Darwin; do
                  plat="''${pair%%:*}"
                  name="''${pair#*:}"
                  mkdir -p "$work/uname-$plat"
                  printf '#!%s\necho %s\n' "${pkgs.bash}/bin/bash" "$name" > "$work/uname-$plat/uname"
                  chmod +x "$work/uname-$plat/uname"
                done

                # resolved_nono_line LABEL PLATFORM ARGS...: runs the real launcher's
                # --dry-run under the given uname shim and prints the nono command.
                resolved_nono_line() {
                  label="$1"
                  plat="$2"
                  shift 2
                  # dry_out, not out: $out is this runCommand's own output path.
                  dry_out="$(PATH="$work/uname-$plat:$PATH" bash "$launcher" --dry-run "$@" 2>&1)" ||
                    fail "$label: the launcher's --dry-run failed: $dry_out"
                  printf '%s\n' "$dry_out" | grep -F -- '--allow-cwd' ||
                    fail "$label: the launcher's --dry-run printed no resolved nono command: $dry_out"
                }

                # dry_run LABEL PLATFORM ARGS...: the launcher's whole --dry-run
                # output under the given uname shim.
                dry_run() {
                  label="$1"
                  plat="$2"
                  shift 2
                  PATH="$work/uname-$plat:$PATH" bash "$launcher" --dry-run "$@" 2>&1 ||
                    fail "$label: the launcher's --dry-run failed (see above)"
                }

                # 1. Default: voice is off, so no host helper is involved.
                default_out="$(dry_run "default" darwin)"
                printf '%s\n' "$default_out" | grep -Fq -- 'off (no host-side launch helper' ||
                  fail "--dry-run does not report voice as off by default: $default_out"
                if printf '%s\n' "$default_out" | grep -Fq -- '--allow-launch-services'; then
                  fail "the launcher still passes nono's LaunchServices opt-in"
                fi

                # 2. --voice is reported, and the sandbox still gets NO LaunchServices
                #    access.
                voice_out="$(dry_run "voice" darwin --voice)"
                printf '%s\n' "$voice_out" | grep -Fq -- 'ON (macOS) -- would start the host-side voice-launch-helper' ||
                  fail "--dry-run does not report the voice helper with --voice: $voice_out"
                if printf '%s\n' "$voice_out" | grep -Fq -- '--allow-launch-services'; then
                  fail "--voice handed the sandbox LaunchServices access: $voice_out"
                fi

                # 3. Any non-Darwin host refuses --voice outright, before any
                #    grant/sudo work.
                set +e
                dry_out="$(PATH="$work/uname-linux:$PATH" bash "$launcher" --dry-run --voice 2>&1)"
                status=$?
                set -e
                [ "$status" -ne 0 ] ||
                  fail "the launcher accepted --voice on a non-Darwin host (exit $status, output: $dry_out)"
                case "$dry_out" in
                *macOS-only*) ;;
                *) fail "the non-Darwin refusal does not say --voice is macOS-only: $dry_out" ;;
                esac

                # 4. --voice cannot be combined with --detached.
                set +e
                dry_out="$(PATH="$work/uname-darwin:$PATH" bash "$launcher" --dry-run --voice --detached 2>&1)"
                status=$?
                set -e
                [ "$status" -ne 0 ] ||
                  fail "the launcher accepted --voice with --detached (exit $status, output: $dry_out)"
                case "$dry_out" in
                *--detached*) ;;
                *) fail "the --voice/--detached refusal does not name --detached: $dry_out" ;;
                esac

                # 5. --detached without voice still resolves, with no voice wiring.
                detached_line="$(resolved_nono_line "detached" darwin --detached | grep -F -- '--detached')" ||
                  fail "--dry-run --detached printed no --detached nono command line"
                if printf '%s\n' "$detached_line" | grep -Fq -- 'allow-launch-services'; then
                  fail "--detached still carries a LaunchServices opt-in: $detached_line"
                fi

                # 6. The widened option and its per-run record are gone from every
                #    script that carried them, and neither profile opens nono's
                #    LaunchServices gate.
                for script in "$launcher" "$shell_sh" "$common_sh"; do
                  if grep -Fq -- '--allow-launch-services' "$script"; then
                    fail "$(basename "$script") still passes nono's LaunchServices opt-in"
                  fi
                  if grep -Fq 'launch_services_flag' "$script"; then
                    fail "$(basename "$script") still records or reads the LaunchServices opt-in"
                  fi
                done
                for profile in "$work_profile" "$dm_profile" "$common_profile"; do
                  if grep -Fq 'allow_launch_services' "$profile"; then
                    fail "$(basename "$profile") still opens nono's LaunchServices gate"
                  fi
                done

                # 7. The voice helper starts from the FOREGROUND path only, with the
                #    store app bundle, before the profile that grants its socket is
                #    generated, and with the token never on argv.
                block_line="$(grep -n -F '# --- Voice: the host-side launch helper' "$launcher" | cut -d: -f1)"
                [ -n "$block_line" ] || fail "start-agent.sh no longer has a voice helper block"
                fg_line="$(grep -n -F 'if [ "$DETACHED_FLAG" != "1" ]; then' "$launcher" | cut -d: -f1)"
                [ -n "$fg_line" ] || fail "start-agent.sh no longer has a foreground branch"
                [ "$block_line" -gt "$fg_line" ] ||
                  fail "the voice helper block is not inside the foreground branch"
                grep -Fq -- '--info-file "$VOICE_INFO_FILE" --parent-pid "$$"' "$launcher" ||
                  fail "the voice helper is not started as a child of this launcher"
                grep -Fq '"$EXTRA_EXT_PATH/node_modules/picrophone-darwin/bin/Picrophone.app"' "$launcher" ||
                  fail "the voice helper is not given the pinned pi-extra-extensions app bundle"
                grep -Fq 'VOICE_GEN_ARGS=(--unix-socket "$PI_VOICE_LAUNCH_SOCKET")' "$launcher" ||
                  fail "the generated profile is no longer granted connect access to exactly the helper's socket"
                grep -Fq 'export PI_VOICE_LAUNCH_SOCKET PI_VOICE_LAUNCH_TOKEN' "$launcher" ||
                  fail "the voice helper's socket and token no longer reach pi through the environment"
                if grep -Fq -- '--token' "$launcher"; then
                  fail "start-agent.sh puts a token on a command line"
                fi
                helper_line="$(grep -n -F -- '--info-file "$VOICE_INFO_FILE"' "$launcher" | cut -d: -f1)"
                gen_line="$(grep -n -F '"$GEN_PROFILE_SH" --base "$BASE_PROFILE"' "$launcher" | head -1 | cut -d: -f1)"
                [ -n "$helper_line" ] && [ -n "$gen_line" ] && [ "$helper_line" -lt "$gen_line" ] ||
                  fail "the voice helper's socket is not bound before the profile that grants it is generated"

                touch $out
              '';

          # picrophone's win32 placeholder (extensions/README.md): 0.10.3 declares
          # an optional dependency that was never published, so the lockfile carries
          # a placeholder `npm ci` accepts and regeneration has to put it back.
          # Regenerating for real needs npm and the registry, so the re-add side is
          # pinned by asserting the update script still contains it.
          picrophone-lockfile =
            pkgs.runCommand "picrophone-lockfile-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.jq
                ];
              }
              ''
                set -eu
                lock=${./extensions/package-lock.json}
                manifest=${./extensions/package.json}
                update_script=${./scripts/update-pi-extensions.sh}
                key="node_modules/picrophone/node_modules/picrophone-win32"

                fail() {
                  echo "picrophone-lockfile-check FAIL: $*" >&2
                  exit 1
                }

                jq empty "$lock" || fail "extensions/package-lock.json is not valid JSON"

                want="$(jq -r '.dependencies.picrophone // "<missing>"' "$manifest")"
                [ "$want" != "<missing>" ] ||
                  fail "extensions/package.json does not declare picrophone"

                # The declared version, the root lock entry and the resolved package
                # entry have to agree, or `npm ci` sees a stale tree.
                got_root="$(jq -r '.packages[""].dependencies.picrophone // "<missing>"' "$lock")"
                [ "$got_root" = "$want" ] ||
                  fail "lockfile root dependency for picrophone is '$got_root', package.json says '$want'"
                got_pkg="$(jq -r '.packages["node_modules/picrophone"].version // "<missing>"' "$lock")"
                [ "$got_pkg" = "$want" ] ||
                  fail "lockfile picrophone entry is '$got_pkg', package.json says '$want'"

                # picrophone-win32 is optional but was never published: the placeholder
                # must exist, be optional, carry the same version, and resolve/verify
                # nothing -- a resolved or integrity field would send npm after a 404.
                jq -e --arg k "$key" --arg v "$want" \
                  '.packages[$k] | .optional == true and .version == $v' "$lock" >/dev/null ||
                  fail "missing optional placeholder entry $key at version $want"
                jq -e --arg k "$key" \
                  '.packages[$k] | (has("resolved") or has("integrity")) | not' "$lock" >/dev/null ||
                  fail "placeholder $key carries resolved/integrity"

                # picrophone-darwin is an ordinary os-gated optional dependency.
                jq -e '.packages["node_modules/picrophone-darwin"] | .optional == true and (.os == ["darwin"])' "$lock" >/dev/null ||
                  fail "node_modules/picrophone-darwin is not an os-gated optional dependency"

                # Regeneration drops the placeholder, so the update script re-adds it.
                grep -Fq "$key" "$update_script" ||
                  fail "scripts/update-pi-extensions.sh no longer re-adds $key after lockfile regeneration"

                touch $out
              '';

          # The two name-keyed gates that keep picrophone honest: dropping either
          # regresses silently (Linux would discover a /voice that cannot record, or
          # the .d.ts trim would de-sign Picrophone.app). Asserted at eval time
          # because a Linux bundle cannot be built on Darwin.
          picrophone-platform-gating =
            assert pkgs.lib.assertMsg
              (builtins.elem "picrophone" self.packages.${system}.pi-extra-extensions.linuxOmittedExtensions)
              "extra-extensions.nix: picrophone must stay in linuxOmittedExtensions (no Linux voice implementation)";
            assert pkgs.lib.assertMsg
              (builtins.elem "picrophone-darwin" self.packages.${system}.pi-extra-extensions.trimImmuneDirs)
              "extra-extensions.nix: picrophone-darwin must stay in trimImmuneDirs (code-signed Picrophone.app)";
            pkgs.runCommand "picrophone-platform-gating-check" { } ''
              touch $out
            '';

          # The picrophone helper and Picrophone.app's binary have to be
          # EXECUTABLE at both ends of their trip: in the built bundle (where Nix
          # normalizes modes) and in the pi-owned agent dir the launcher reseeds.
          # The seeding half runs the launcher's own seed_bundle_as_pi against a
          # store-like source and a destination that already lost the exec bit; the
          # built bundle's own modes are only asserted on Darwin.
          extension-bundle-modes =
            pkgs.runCommand "extension-bundle-modes-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnugrep
                ];
                bundle = self.packages.${system}.pi-extra-extensions;
                isDarwin = if pkgs.stdenv.hostPlatform.isDarwin then "1" else "0";
              }
              ''
                set -eu

                fail() {
                  echo "extension-bundle-modes-check FAIL: $*" >&2
                  exit 1
                }

                launcher=${./scripts/start-agent.sh}

                # 1. Both bundles are seeded through the mode-preserving function,
                #    and nothing copies with --no-preserve=mode again.
                seeded="$(grep -Fc 'seed_bundle_as_pi "' "$launcher" || true)"
                [ "$seeded" = 2 ] ||
                  fail "start-agent.sh seeds $seeded bundle(s) through seed_bundle_as_pi, expected 2 (extensions and skills)"
                if grep -Fq -- '--no-preserve=mode' "$launcher"; then
                  fail "start-agent.sh still copies with --no-preserve=mode, which drops the store's exec bits"
                fi

                # 2. The built bundle ships both binaries executable.
                helper="$bundle/node_modules/picrophone-darwin/bin/picrophone"
                app="$bundle/node_modules/picrophone-darwin/bin/Picrophone.app/Contents/MacOS/Picrophone"
                if [ "$isDarwin" = 1 ]; then
                  for bin in "$helper" "$app"; do
                    [ -f "$bin" ] || fail "the built bundle is missing $bin"
                    [ -x "$bin" ] ||
                      fail "not executable in the built bundle: $bin (mode $(stat -c '%a' "$bin"))"
                  done
                fi

                # 3. Seeding: a read-only store-like source over a destination an
                #    earlier mode-dropping copy already flattened.
                work="$PWD/work"
                mkdir -p "$work/src/bin/Picrophone.app/Contents/MacOS" "$work/dest/bin"
                printf 'helper\n' > "$work/src/bin/picrophone"
                printf 'app\n' > "$work/src/bin/Picrophone.app/Contents/MacOS/Picrophone"
                printf '{}\n' > "$work/src/package.json"
                printf 'stale\n' > "$work/dest/bin/picrophone"
                chmod 0555 "$work/src/bin" "$work/src/bin/Picrophone.app/Contents/MacOS"
                chmod 0555 "$work/src/bin/picrophone" "$work/src/bin/Picrophone.app/Contents/MacOS/Picrophone"
                chmod 0444 "$work/src/package.json"
                chmod 0644 "$work/dest/bin/picrophone"

                # The real function body, run with `sudo -u pi` reduced to the
                # command itself (the build user owns every path here).
                awk '/^seed_bundle_as_pi/ { infn = 1 } infn { print } infn && /^}/ { exit }' "$launcher" > "$work/seed_fn.sh"
                grep -Fq -- 'cp -R --preserve=mode' "$work/seed_fn.sh" ||
                  fail "start-agent.sh's seed_bundle_as_pi no longer copies with --preserve=mode"
                grep -Fq -- 'chmod -R u+w' "$work/seed_fn.sh" ||
                  fail "start-agent.sh's seed_bundle_as_pi no longer restores owner write on the copy"
                sudo() {
                  while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
                  "$@"
                }
                . "$work/seed_fn.sh"

                seed_bundle_as_pi "$work/src" "$work/dest" ||
                  fail "seed_bundle_as_pi failed"

                [ "$(cat "$work/dest/bin/picrophone")" = helper ] ||
                  fail "seeding did not replace an existing destination file's contents"
                for f in "$work/dest/bin/picrophone" "$work/dest/bin/Picrophone.app/Contents/MacOS/Picrophone" \
                  "$work/dest/bin" "$work/dest/bin/Picrophone.app/Contents/MacOS"; do
                  [ -x "$f" ] || fail "not executable after seeding: $f (mode $(stat -c '%a' "$f"))"
                  [ -w "$f" ] || fail "not owner-writable after seeding, so the next launch cannot reseed: $f"
                done
                [ -x "$work/dest/bin/picrophone" ] ||
                  fail "reseeding did not restore the exec bit on a destination file that had lost it"

                # 4. A second seed over the freshly seeded tree is idempotent.
                seed_bundle_as_pi "$work/src" "$work/dest" ||
                  fail "a second seeding run over an existing destination failed"
                [ -x "$work/dest/bin/picrophone" ] ||
                  fail "a second seeding run lost the exec bit"

                # 5. The read-only source is never rewritten.
                [ "$(stat -c '%a' "$work/src/bin/picrophone")" = 555 ] ||
                  fail "seeding changed the source tree's modes"

                touch $out
              '';

          # Startup diagnostics for extra-extensions.nix's
          # picrophoneOpenDiagnostics: deterministic under `node --test` with a fake
          # clock and a fake child, plus the source the build ships wired to it.
          picrophone-open-diagnostics =
            pkgs.runCommand "picrophone-open-diagnostics-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                diagnostics = self.packages.${system}.pi-extra-extensions.picrophoneOpenDiagnostics;
                diagnosticsTest = picrophoneOpenDiagnosticsTest;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-open-diagnostics-check FAIL: $*" >&2
                  exit 1
                }

                # Byte-identical to what installPhase writes beside mac.ts.
                printf '%s' "$diagnostics" > "$work/open-diagnostics.mjs"
                printf '%s' "$diagnosticsTest" > "$work/open-diagnostics.test.mjs"

                # Failure, timeout, connection, stop and cleanup decisions.
                (cd "$work" && node --test open-diagnostics.test.mjs) ||
                  fail "the open-launch diagnostics tests failed"

                # The bundle carries the module as mac.ts imports it.
                native="$bundle/node_modules/picrophone/extension/voice/native"
                mac="$native/mac.ts"
                [ -f "$mac" ] || fail "the built bundle is missing $mac"
                cmp -s "$work/open-diagnostics.mjs" "$native/open-diagnostics.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                # One single-line wiring call carries the failure sink and the
                # socket release; the timeout is the module's own bound.
                grep -Fq 'createOpenLaunch({ timeoutMs: OPEN_CONNECT_TIMEOUT_MS, log, onMessage, cleanup })' "$mac" ||
                  fail "mac.ts does not wire the diagnostics to open, the warn sink and cleanup"

                for needle in \
                  'from "./open-diagnostics.mjs"' \
                  'launch.track(child)' \
                  'launch.connected()' \
                  'launch.stopped()' \
                  'launch.spawnFailed(e)' \
                  'launch.exited(code, signal)' \
                  'launch.listenFailed('
                do
                  grep -Fq "$needle" "$mac" ||
                    fail "mac.ts is not wired to the diagnostics ('$needle' absent)"
                done

                # Stop must silence the pending timeout instead of reporting it.
                grep -A1 -F 'stopped = true;' "$mac" | grep -Fq 'launch.stopped();' ||
                  fail "stop() does not tell the diagnostics the session is over"

                # Transcripts and audio never reach the log file.
                if grep -Fq 'JSON.stringify(obj)' "$mac"; then
                  fail "mac.ts still logs whole STT messages (transcripts)"
                fi
                grep -Fq 'messageTypeName(obj)' "$mac" ||
                  fail "STT logging does not reduce to the message type"

                touch $out
              '';

          # Playback diagnostics for extra-extensions.nix's
          # picrophoneTtsDiagnostics: deterministic under `node --test` against a fake
          # child, plus the source the build ships wired to it out to Pi's UI.
          picrophone-tts-diagnostics =
            pkgs.runCommand "picrophone-tts-diagnostics-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                ttsDiagnostics = self.packages.${system}.pi-extra-extensions.picrophoneTtsDiagnostics;
                ttsDiagnosticsTest = picrophoneTtsDiagnosticsTest;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-tts-diagnostics-check FAIL: $*" >&2
                  exit 1
                }

                # Byte-identical to what installPhase writes beside mac.ts.
                printf '%s' "$ttsDiagnostics" > "$work/tts-diagnostics.mjs"
                printf '%s' "$ttsDiagnosticsTest" > "$work/tts-diagnostics.test.mjs"

                # Success, exit statuses, a signal, a stop, a timeout, the stderr tail
                # and the scrubber.
                (cd "$work" && node --test tts-diagnostics.test.mjs) ||
                  fail "the tts playback diagnostics tests failed"

                native="$bundle/node_modules/picrophone/extension/voice/native"
                voice="$bundle/node_modules/picrophone/extension/voice"
                mac="$native/mac.ts"
                index="$bundle/node_modules/picrophone/extension/index.ts"
                [ -f "$mac" ] || fail "the built bundle is missing $mac"
                cmp -s "$work/tts-diagnostics.mjs" "$native/tts-diagnostics.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                # The synth itself never runs in the sandbox: speak() asks the host
                # helper instead.
                if grep -Fq 'spawn(BIN, args, { stdio: ["pipe", "ignore", "ignore"] });' "$mac"; then
                  fail "speak() still spawns the tts binary inside the sandbox"
                fi

                for needle in \
                  'from "./tts-diagnostics.mjs"' \
                  'createTtsRun({' \
                  'warn: opts.warn' \
                  'redact: redactSpokenText(text)' \
                  'tts.track(child)' \
                  'tts.exited(code, signal)' \
                  'tts.spawnFailed(e)' \
                  'tts.timedOut()' \
                  'tts.stopped()'
                do
                  grep -Fq "$needle" "$mac" ||
                    fail "mac.ts is not wired to the tts diagnostics ('$needle' absent)"
                done

                # The safety timer reports the timeout before the SIGKILL it fires.
                grep -A3 -F 'tts.timedOut();' "$mac" | grep -Fq 'child.kill("SIGKILL")' ||
                  fail "the speak() safety timer does not end the run's timeout"

                # An intentional kill silences the warning it would otherwise raise.
                grep -A2 -F 'kill: () => {' "$mac" | grep -Fq 'tts.stopped();' ||
                  fail "SpeakHandle.kill() does not tell the diagnostics the playback was stopped"

                # The sink travels from the UI to speak(), through the providers.
                grep -Fq 'warn?: (message: string) => void;' "$voice/protocol.ts" ||
                  fail "SpeakOptions carries no warn sink"
                for provider in "$voice/tts/system.ts" "$voice/tts/qwen.ts"; do
                  grep -Fq 'warn: opts.warn' "$provider" ||
                    fail "$(basename "$provider") does not pass the warn sink to speak()"
                done
                grep -Fq 'ctx.ui.notify("picrophone: " + message, "error")' "$index" ||
                  fail "index.ts does not route the tts warning to Pi's UI"
                [ "$(grep -Fc 'warn })' "$index")" = 2 ] ||
                  fail "not both speak() calls in index.ts carry the warn sink"

                # The spoken text is neither logged nor persisted.
                if grep -Eq 'log\([^)]*text' "$mac"; then
                  fail "mac.ts logs the spoken text"
                fi
                if grep -Fq 'appendFileSync' "$work/tts-diagnostics.mjs"; then
                  fail "the tts diagnostics module writes to disk"
                fi

                touch $out
              '';

          # picrophone's speech output goes to the host helper instead of a sandboxed
          # `picrophone tts` child (extra-extensions.nix's picrophoneTtsPlayback):
          # deterministic under `node --test` with a fake clock and socket, plus the
          # shipped source wired to it with the spoken text confined to the request.
          picrophone-tts-playback =
            pkgs.runCommand "picrophone-tts-playback-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                ttsPlayback = self.packages.${system}.pi-extra-extensions.picrophoneTtsPlayback;
                ttsPlaybackTest = picrophoneTtsPlaybackTest;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-tts-playback-check FAIL: $*" >&2
                  exit 1
                }

                # Byte-identical to what installPhase writes beside mac.ts.
                printf '%s' "$ttsPlayback" > "$work/tts-playback.mjs"
                printf '%s' "$ttsPlaybackTest" > "$work/tts-playback.test.mjs"

                # No helper, one request, a finished playback, a refusal, a broken
                # transport, a barge-in and the no-second-outcome rule.
                (cd "$work" && node --test tts-playback.test.mjs) ||
                  fail "the tts playback request tests failed"

                native="$bundle/node_modules/picrophone/extension/voice/native"
                mac="$native/mac.ts"
                [ -f "$mac" ] || fail "the built bundle is missing $mac"
                cmp -s "$work/tts-playback.mjs" "$native/tts-playback.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                for needle in \
                  'from "./tts-playback.mjs"' \
                  'requestTtsPlayback({' \
                  'tts.track(child);'
                do
                  grep -Fq "$needle" "$mac" ||
                    fail "mac.ts is not wired to the host helper ('$needle' absent)"
                done

                # The synth never runs in the sandbox, and the text is never an
                # argument to anything.
                if grep -Fq 'args.push("--voice", opts.voiceId);' "$mac"; then
                  fail "mac.ts still builds the tts command line inside the sandbox"
                fi
                if grep -Fq 'spawn(BIN, args, { stdio: ["pipe", "ignore", "ignore"] });' "$mac"; then
                  fail "speak() still spawns the tts binary inside the sandbox"
                fi

                # The spoken text reaches neither the log file nor a module's log.
                if grep -Eq 'log\([^)]*text' "$mac"; then
                  fail "mac.ts logs the spoken text"
                fi
                if grep -Eq 'log\([^)]*(text|spoken)' "$work/tts-playback.mjs"; then
                  fail "tts-playback.mjs logs the spoken text"
                fi

                touch $out
              '';

          # picrophone's launch request goes to the host helper instead of `open`
          # (extra-extensions.nix's picrophoneVoiceLaunch): deterministic under
          # `node --test` with a fake clock and socket, plus the shipped source wired
          # to it with no direct-open fallback.
          picrophone-voice-launch =
            pkgs.runCommand "picrophone-voice-launch-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                voiceLaunch = self.packages.${system}.pi-extra-extensions.picrophoneVoiceLaunch;
                voiceLaunchTest = picrophoneVoiceLaunchTest;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-voice-launch-check FAIL: $*" >&2
                  exit 1
                }

                # Byte-identical to what installPhase writes beside mac.ts.
                printf '%s' "$voiceLaunch" > "$work/voice-launch.mjs"
                printf '%s' "$voiceLaunchTest" > "$work/voice-launch.test.mjs"

                (cd "$work" && node --test voice-launch.test.mjs) ||
                  fail "the voice launch request tests failed"

                native="$bundle/node_modules/picrophone/extension/voice/native"
                mac="$native/mac.ts"
                [ -f "$mac" ] || fail "the built bundle is missing $mac"
                cmp -s "$work/voice-launch.mjs" "$native/voice-launch.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                for needle in \
                  'from "./voice-launch.mjs"' \
                  'requestVoiceLaunch({ argv: args.slice(3), log })' \
                  'launch.track(child);'
                do
                  grep -Fq "$needle" "$mac" ||
                    fail "mac.ts is not wired to the host helper ('$needle' absent)"
                done

                # The sandbox never hands an app to LaunchServices itself: the app
                # bundle and executable are the helper's to choose.
                if grep -Fq 'spawn("open"' "$mac"; then
                  fail "mac.ts still spawns open directly"
                fi
                if grep -Fq 'args.slice(0)' "$mac"; then
                  fail "mac.ts sends the app bundle to the host helper"
                fi

                touch $out
              '';

          # picrophone's wake phrases (extra-extensions.nix's picrophoneWakePhrases):
          # `node --test` on the payload, plus the shipped index.ts gating every
          # utterance through it without swallowing the bare stop and mute words.
          picrophone-wake-phrases =
            pkgs.runCommand "picrophone-wake-phrases-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                wakePhrases = self.packages.${system}.pi-extra-extensions.picrophoneWakePhrases;
                wakePhrasesTest = picrophoneWakePhrasesTest;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-wake-phrases-check FAIL: $*" >&2
                  exit 1
                }

                # Byte-identical to what installPhase writes beside mac.ts.
                printf '%s' "$wakePhrases" > "$work/wake-phrases.mjs"
                printf '%s' "$wakePhrasesTest" > "$work/wake-phrases.test.mjs"

                (cd "$work" && node --test wake-phrases.test.mjs) ||
                  fail "the wake-phrase tests failed"

                native="$bundle/node_modules/picrophone/extension/voice/native"
                index="$bundle/node_modules/picrophone/extension/index.ts"
                [ -f "$native/wake-phrases.mjs" ] || fail "the built bundle is missing $native/wake-phrases.mjs"
                [ -f "$index" ] || fail "the built bundle is missing $index"
                cmp -s "$work/wake-phrases.mjs" "$native/wake-phrases.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                for needle in \
                  'from "./voice/native/wake-phrases.mjs"' \
                  'const wake = detectWake(' \
                  'detectWake(text, wakePhrases(), "start")' \
                  'const interruption = detectWake(' \
                  'detectWake(text, wakePhrases(), "anywhere")' \
                  'wake.rest' \
                  'if (!wake.heard) {' \
                  'playChime("blip");' \
                  'wakeOverride = parsed.phrases;' \
                  'pi.registerCommand("wake", {'
                do
                  grep -Fq "$needle" "$index" ||
                    fail "index.ts is not wired to the wake phrases ('$needle' absent)"
                done

                # A bare stop or mute word is still heard without a wake phrase: the
                # wake gate sits after both.
                stop_line=$(grep -n 'if (muted ? containsStopWord(text) : isStopWord(text)) {' "$index" | head -1 | cut -d: -f1)
                mute_line=$(grep -n 'if (isMuteWord(text)) {' "$index" | head -1 | cut -d: -f1)
                gate_line=$(grep -n 'const wake = detectWake(' "$index" | head -1 | cut -d: -f1)
                [ -n "$stop_line" ] && [ -n "$mute_line" ] && [ -n "$gate_line" ] ||
                  fail "index.ts no longer decides stop, mute and wake in one place"
                [ "$stop_line" -lt "$gate_line" ] ||
                  fail "the wake gate runs before the stop word, so a bare stop would be ignored"
                [ "$mute_line" -lt "$gate_line" ] ||
                  fail "the wake gate swallowed the bare mute word"

                touch $out
              '';

          # picrophone's one spoken acknowledgment per thinking turn
          # (extra-extensions.nix's picrophoneAckTimer): the state machine under
          # `node --test` on a fake clock, plus index.ts replacing upstream's hum
          # with it and cancelling it on every outcome.
          picrophone-ack-timer =
            pkgs.runCommand "picrophone-ack-timer-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                ackTimer = self.packages.${system}.pi-extra-extensions.picrophoneAckTimer;
                ackTimerTest = picrophoneAckTimerTest;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-ack-timer-check FAIL: $*" >&2
                  exit 1
                }

                printf '%s' "$ackTimer" > "$work/ack-timer.mjs"
                printf '%s' "$ackTimerTest" > "$work/ack-timer.test.mjs"

                (cd "$work" && node --test ack-timer.test.mjs) ||
                  fail "the acknowledgment timer tests failed"

                native="$bundle/node_modules/picrophone/extension/voice/native"
                index="$bundle/node_modules/picrophone/extension/index.ts"
                [ -f "$native/ack-timer.mjs" ] || fail "the built bundle is missing $native/ack-timer.mjs"
                [ -f "$index" ] || fail "the built bundle is missing $index"
                cmp -s "$work/ack-timer.mjs" "$native/ack-timer.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                for needle in \
                  'from "./voice/native/ack-timer.mjs"' \
                  'startAcknowledgment(ctx);' \
                  'stopAcknowledgment("the reply started speaking");' \
                  'stopAcknowledgment("the turn ended");' \
                  'stopAcknowledgment("voice mode stopped");' \
                  'stopAcknowledgment("speech was interrupted");' \
                  'ack?.cancel(reason);' \
                  'acknowledge: (phrase) => enqueueSpeak(phrase, ctx, "acknowledgment"),'
                do
                  grep -Fq "$needle" "$index" ||
                    fail "index.ts is not wired to the acknowledgment ('$needle' absent)"
                done

                # The phrase is spoken through the reply queue, which keeps one sound
                # from starting on top of another.
                [ "$(grep -Fc 'stopAcknowledgment("the reply started speaking");' "$index")" -ge 2 ] ||
                  fail "a reply no longer cancels the pending acknowledgment"

                # The hum is gone, not merely unused.
                for gone in 'cues?.hum()' 'stopHum' 'humming';
                do
                  if grep -Fq "$gone" "$index"; then
                    fail "index.ts still carries the hum ('$gone' present)"
                  fi
                done

                touch $out
              '';

          # picrophone's system voice settings (extra-extensions.nix's
          # picrophoneVoiceConfig): the config-compatibility rules under
          # `node --test`, plus the built index.ts, mac.ts and system.ts carrying the
          # voice and the rate out to the host helper, never to a local process.
          picrophone-voice-settings =
            pkgs.runCommand "picrophone-voice-settings-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                voiceConfig = self.packages.${system}.pi-extra-extensions.picrophoneVoiceConfig;
                voiceConfigTest = picrophoneVoiceConfigTest;
                wakePhrases = self.packages.${system}.pi-extra-extensions.picrophoneWakePhrases;
                helper = ./voice-launch-helper/main.go;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-voice-settings-check FAIL: $*" >&2
                  exit 1
                }

                printf '%s' "$voiceConfig" > "$work/voice-config.mjs"
                printf '%s' "$wakePhrases" > "$work/wake-phrases.mjs"
                printf '%s' "$voiceConfigTest" > "$work/voice-config.test.mjs"

                (cd "$work" && node --test voice-config.test.mjs) ||
                  fail "the voice settings tests failed"

                native="$bundle/node_modules/picrophone/extension/voice/native"
                index="$bundle/node_modules/picrophone/extension/index.ts"
                mac="$native/mac.ts"
                system="$bundle/node_modules/picrophone/extension/voice/tts/system.ts"
                protocol="$bundle/node_modules/picrophone/extension/voice/protocol.ts"
                for f in "$native/voice-config.mjs" "$index" "$mac" "$system" "$protocol";
                do
                  [ -f "$f" ] || fail "the built bundle is missing $f"
                done
                cmp -s "$work/voice-config.mjs" "$native/voice-config.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                for needle in \
                  'from "./voice/native/voice-config.mjs"' \
                  'system: Type.Optional(' \
                  'rate: Type.Optional(Type.Number({ minimum: TTS_RATE_MIN, maximum: TTS_RATE_MAX })),' \
                  'phrases: Type.Optional(' \
                  'system: { voice: DEFAULT_TTS_VOICE, rate: DEFAULT_TTS_RATE }' \
                  'wake: { phrases: DEFAULT_WAKE_PHRASES.slice() }' \
                  'const settings = resolveVoiceSettings(cfg);' \
                  'voiceId: settings.voice, rate: settings.rate' \
                  'resolveVoiceSettings(readConfig().config).wakePhrases' \
                  '...systemSpeak(), warn'
                do
                  grep -Fq "$needle" "$index" ||
                    fail "index.ts does not carry the voice settings ('$needle' absent)"
                done

                # The stack's own default voice is a named constant, is what the seeded
                # file carries, and is accepted by the host helper's pattern (letters,
                # digits, space and . _ : - up to 64 characters).
                grep -Fq 'DEFAULT_TTS_VOICE = "com.apple.voice.compact.en-GB.Daniel"' "$work/voice-config.mjs" ||
                  fail "the stack no longer defaults to the installed compact en-GB voice"
                printf '%s' 'com.apple.voice.compact.en-GB.Daniel' |
                  grep -Eq '^[A-Za-z0-9 ._:-]{1,64}$' ||
                  fail "the default voice is not a voice identifier the host helper accepts"
                grep -Fq 'ttsVoicePattern' "$helper" ||
                  fail "the host helper no longer validates the voice identifier"

                # The voice and the rate reach the helper's request, and nothing
                # in the sandbox builds them into a command line.
                grep -Fq 'rate?: number;' "$protocol" || fail "SpeakOptions has no rate"
                grep -Fq 'voiceId: opts.voiceId, rate: opts.rate, warn: opts.warn' "$system" ||
                  fail "the system provider does not pass the voice and rate on"
                grep -Fq 'rate: opts.rate,' "$mac" || fail "mac.ts does not hand the rate to the helper"
                if grep -Fq 'args.push("--rate"' "$mac"; then
                  fail "mac.ts still builds a tts command line inside the sandbox"
                fi

                # The window the extension normalizes a rate into is the window the host
                # helper accepts: a rate the extension allows must never be refused on
                # the way through.
                grep -Fq 'TTS_RATE_MIN = 0.5' "$work/voice-config.mjs" ||
                  fail "the extension's rate window no longer starts at 0.5"
                grep -Fq 'TTS_RATE_MAX = 2.0' "$work/voice-config.mjs" ||
                  fail "the extension's rate window no longer ends at 2.0"
                grep -Fq 'ttsRateMin = 0.5' "$helper" ||
                  fail "the host helper's rate window no longer starts at 0.5"
                grep -Fq 'ttsRateMax = 2.0' "$helper" ||
                  fail "the host helper's rate window no longer ends at 2.0"

                # The rate a request names is a factor of each engine's own
                # default, and the helper owns the translation: a native AV rate
                # and a words-per-minute integer are what reach picrophone's argv,
                # never the factor itself.
                grep -Fq 'avDefaultRate = 0.5' "$helper" ||
                  fail "the host helper's AV default rate is no longer 0.5"
                grep -Fq 'sayDefaultWPM = 175' "$helper" ||
                  fail "the host helper's say default rate is no longer 175 words per minute"
                grep -Fq 'nativeRate(o.engine, o.rate)' "$helper" ||
                  fail "the host helper no longer translates the rate factor before its argv"

                # The notice names the engines the rate does not reach, so a qwen
                # or auto session is never told it speaks at a rate of its own.
                grep -Fq 'only av and say have a rate' "$work/voice-config.mjs" ||
                  fail "the voice notice no longer says which engines take a rate"

                touch $out
              '';

          # picrophone's conversational follow-up window (see extra-extensions.nix's
          # picrophoneFollowUpWindow): the window's state machine runs under
          # `node --test` on a fake clock, and index.ts is asserted to open it from
          # a finished reply only and to close it on every outcome.
          picrophone-follow-up-window =
            pkgs.runCommand "picrophone-follow-up-window-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.nodejs_24
                ];
                followUpWindow = self.packages.${system}.pi-extra-extensions.picrophoneFollowUpWindow;
                followUpWindowTest = picrophoneFollowUpWindowTest;
                bundle = self.packages.${system}.pi-extra-extensions;
              }
              ''
                set -eu
                work="$PWD/work"
                mkdir -p "$work/home" "$work/tmp"
                export HOME="$work/home"
                export TMPDIR="$work/tmp"

                fail() {
                  echo "picrophone-follow-up-window-check FAIL: $*" >&2
                  exit 1
                }

                printf '%s' "$followUpWindow" > "$work/follow-up-window.mjs"
                printf '%s' "$followUpWindowTest" > "$work/follow-up-window.test.mjs"

                (cd "$work" && node --test follow-up-window.test.mjs) ||
                  fail "the follow-up window tests failed"

                native="$bundle/node_modules/picrophone/extension/voice/native"
                index="$bundle/node_modules/picrophone/extension/index.ts"
                [ -f "$native/follow-up-window.mjs" ] || fail "the built bundle is missing $native/follow-up-window.mjs"
                [ -f "$index" ] || fail "the built bundle is missing $index"
                cmp -s "$work/follow-up-window.mjs" "$native/follow-up-window.mjs" ||
                  fail "the module beside mac.ts is not the payload this check ran"

                for needle in \
                  'from "./voice/native/follow-up-window.mjs"' \
                  'createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS })' \
                  'if (!replySpoken) return;' \
                  'followUp.arm();' \
                  'if (kind === "reply") replySpoken = true;' \
                  'enqueueSpeak(phrase, ctx, "acknowledgment")' \
                  'if (!followUp.isOpen()) break;' \
                  'followUp.close("the next turn started");' \
                  'followUp.close("speech was interrupted");' \
                  'followUp.close("voice mode stopped");' \
                  'replySpoken = false;'
                do
                  grep -Fq "$needle" "$index" ||
                    fail "index.ts is not wired to the follow-up window ('$needle' absent)"
                done

                # Only a reply opens it, so an acknowledgment never does: the
                # acknowledgment is queued as itself and the window's own arm
                # point is guarded by whether a reply spoke this turn.
                [ "$(grep -Fc 'enqueueSpeak(phrase, ctx, "acknowledgment")' "$index")" = 1 ] ||
                  fail "the acknowledgment is no longer queued as an acknowledgment"
                [ "$(grep -Fc 'replySpoken = true;' "$index")" = 1 ] ||
                  fail "the reply is recorded in more than one place"

                # Exactly two reply outcomes arm it, and nowhere else does.
                [ "$(grep -Fc 'openFollowUp();' "$index")" = 2 ] ||
                  fail "index.ts does not arm the follow-up window at both reply outcomes"
                [ "$(grep -Fc 'followUp.close(' "$index")" = 3 ] ||
                  fail "index.ts does not close the follow-up window on a new turn, a barge-in and voice off"
                [ "$(grep -Fc 'if (!followUp.isOpen()) break;' "$index")" = 1 ] ||
                  fail "the follow-up window is consulted nowhere but the wake gate"

                # Bare stop and mute still come first, and the window only decides
                # what happens after the wake gate found no phrase.
                stop_line=$(grep -n 'if (muted ? containsStopWord(text) : isStopWord(text)) {' "$index" | head -1 | cut -d: -f1)
                mute_line=$(grep -n 'if (isMuteWord(text)) {' "$index" | head -1 | cut -d: -f1)
                gate_line=$(grep -n 'const wake = detectWake(' "$index" | head -1 | cut -d: -f1)
                follow_line=$(grep -n 'if (!followUp.isOpen()) break;' "$index" | head -1 | cut -d: -f1)
                [ -n "$stop_line" ] && [ -n "$mute_line" ] && [ -n "$gate_line" ] && [ -n "$follow_line" ] ||
                  fail "index.ts no longer decides stop, mute and the wake gate in one place"
                [ "$stop_line" -lt "$follow_line" ] ||
                  fail "the follow-up window runs before the stop word"
                [ "$mute_line" -lt "$follow_line" ] ||
                  fail "the follow-up window swallowed the bare mute word"
                [ "$gate_line" -lt "$follow_line" ] ||
                  fail "the follow-up window runs before the wake gate"

                touch $out
              '';
        };

        aggregateCheck =
          pkgs.runCommand "aggregate-check"
            {
              buildInputs =
                builtins.attrValues self.packages.${system}
                ++ map (app: app.drv) (builtins.attrValues self.apps.${system})
                ++ builtins.attrValues fixtureChecks;
            }
            ''
              touch $out
            '';
      in
      {
        packages = {
          inherit (pkgsUnstable) nono pi-coding-agent;

          # Standalone, opt-in convenience path for pre-built npm/git extensions
          # (extra-extensions.nix, extensions/README.md). Not wired into any
          # profile build; consumed by the launcher at run time.
          pi-extra-extensions = import ./extra-extensions.nix { inherit pkgs; };

          # The same for the build-time pinned agent skills bundle
          # (extra-skills.nix).
          pi-extra-skills = import ./extra-skills.nix {
            inherit pkgs;
            agentSkills = agent-skills;
            skillsGolang = skills-golang;
            skillsKubernetes = skills-kubernetes;
            skillsNixos = skills-nixos;
          };

          approval-helper = pkgs.buildGoModule {
            pname = "approval-helper";
            version = "0.1.0";
            src = ./approval-helper;
            vendorHash = null;

            doCheck = true;
            checkPhase = ''
              runHook preCheck
              go test ./...
              runHook postCheck
            '';
          };

          # Host-side launcher for picrophone's macOS voice app
          # (voice-launch-helper/main.go). Started only by a --voice foreground
          # launch; stdlib-only.
          voice-launch-helper = pkgs.buildGoModule {
            pname = "voice-launch-helper";
            version = "0.1.0";
            src = ./voice-launch-helper;
            vendorHash = null;

            doCheck = true;
            checkPhase = ''
              runHook preCheck
              go test ./...
              runHook postCheck
            '';
          };
        };

        apps = {
          start-agent = mkAppWithDrv {
            # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
            drv = pkgs.writeShellApplication {
              name = "start-agent";
              # lib-common.sh's share_grant/share_release use `setfacl` and `find`
              # on Linux; macOS's `chmod +a` equivalent needs no extra package.
              runtimeInputs = [
                pkgs.jq
                pkgs.git
                self.packages.${system}.approval-helper
                pkgs.coreutils
                pkgs.findutils
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
                export PI_STACK_PI_BIN=${pkgsUnstable.pi-coding-agent}/bin/pi
                export PI_STACK_JQ_BIN=${pkgs.jq}/bin/jq
                export PI_STACK_APPROVAL_HELPER_BIN=${self.packages.${system}.approval-helper}/bin/approval-helper
                export PI_STACK_VOICE_LAUNCH_HELPER_BIN=${
                  self.packages.${system}.voice-launch-helper
                }/bin/voice-launch-helper
                export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
                export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
              ''
              + builtins.readFile ./scripts/start-agent.sh;
            };
          };

          # nix run .#ps -> scripts/ps.sh: lists every live nono session. Every
          # session shares ONE nono XDG_STATE_HOME, so this is a single `nono ps`.
          ps = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-ps";
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
              ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              ''
              + builtins.readFile ./scripts/ps.sh;
            };
          };

          # nix run .#attach [-- <name>] -> scripts/attach.sh: attaches to an
          # existing session. <name> is optional when exactly one MAIN session is live.
          attach = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-attach";
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
              ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              ''
              + builtins.readFile ./scripts/attach.sh;
            };
          };

          # nix run .#stop [-- <name>] -> scripts/stop.sh: stops a run and
          # releases its live-shared paths. <name> is optional when exactly one
          # candidate (live session, or leftover crashed-launch bookkeeping)
          # exists.
          stop = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-stop";
              # lib-common.sh's share_release undoes start-agent.sh's live file
              # sharing: `setfacl` plus `find` on Linux.
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
                pkgs.findutils
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              ''
              + builtins.readFile ./scripts/stop.sh;
            };
          };

          shell = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-shell";
              # lib-common.sh's share_grant/share_release re-share this run's paths
              # and release them: `setfacl` plus `find` on Linux.
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
                pkgs.findutils
                self.packages.${system}.approval-helper
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
                export PI_STACK_JQ_BIN=${pkgs.jq}/bin/jq
                export PI_STACK_APPROVAL_HELPER_BIN=${self.packages.${system}.approval-helper}/bin/approval-helper
                export PI_STACK_BASH_BIN=${pkgs.bashInteractive}/bin/bash
                export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
                export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
              ''
              + builtins.readFile ./scripts/shell.sh;
            };
          };

          gen-kubeconfig = mkAppWithDrv {
            # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
            drv = pkgs.writeShellApplication {
              name = "gen-kubeconfig";
              runtimeInputs = [
                pkgs.kubectl
                pkgs.jq
              ];
              text = builtins.readFile ./scripts/gen-kubeconfig.sh;
            };
          };

          # nix run .#update-pi-extensions -> refreshes extensions/package-lock.json
          # and fills in unset hashes in extensions/git-extensions.nix.
          # Requires network access.
          update-pi-extensions = mkAppWithDrv {
            # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
            drv = pkgs.writeShellApplication {
              name = "update-pi-extensions";
              runtimeInputs = [
                pkgs.nodejs-slim_24
                pkgs.nix-prefetch-github
                pkgs.nix
                pkgs.gnused
                pkgs.gnugrep
                pkgs.prefetch-npm-deps
              ];
              text = builtins.readFile ./scripts/update-pi-extensions.sh;
            };
          };
        };

        checks = fixtureChecks // {
          agent-validate = aggregateCheck;
        };

        devShells.default = pkgs.mkShell {
          # yq-go (mikefarah/yq) sits alongside jq, chosen over the Python-based
          # kislyuk/yq to avoid pulling Python into the environment.
          packages = [
            pkgs.nodejs-slim_24
            pkgs.jq
            pkgs.yq-go
            pkgs.kubectl
            scripts.packages.${system}.agent-plan-create
            scripts.packages.${system}.agent-validate
          ];
        };
      }
    );
}
