/**
 * Behaviour of the message inbox (personas/work/agent/extensions/message-inbox).
 *
 * Everything runs against a real temporary directory and an injected watcher,
 * so no case depends on the filesystem delivering watch events; the last case
 * drives the real `fs.watch` and skips where no events arrive. See
 * nix/agentic-ai-stack/README.md, "Message inbox".
 *
 * A harness cannot create a directory in the `pi` group, so the directory cases
 * inject the owner the filesystem really produces and assert the pinned gid on
 * its own.
 *
 * The subagent cases drive one fake bus per session, because the announcement
 * reaches only the parent's bus while the registry behind it is process-global
 * — every session id here is therefore unique to its case.
 */

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

import {
	createMessage,
	createMessageInbox,
	CUSTOM_TYPE,
	DELIVERY,
	expectedOwner,
	INBOX_DIRECTORY,
	INBOX_GID,
	INBOX_MODE,
	INBOX_PERMISSIONS,
	inspectDirectory,
	isChildSession,
	isMessageHeader,
	subscribeChildSessions,
	SUBAGENT_CHILD_DISPOSED,
	SUBAGENT_CHILD_SESSION_CREATED,
	validateDirectory,
} from "./inbox.mjs";

function fakeStat({
	uid = 10001,
	gid = 10001,
	mode = 0o42770,
	symlink = false,
	directory = true,
} = {}) {
	return {
		uid,
		gid,
		mode,
		isSymbolicLink: () => symlink,
		isDirectory: () => directory,
	};
}

function setup(t, overrides = {}) {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "message-inbox-"));
	const directory = path.join(root, "inbox");
	const deliveries = [];
	const notices = [];
	const watcher = fakeWatcher();
	const expected = processOwner();
	const inbox = createMessageInbox({
		directory,
		send: (message) => {
			deliveries.push(message);
		},
		notify: (text, type) => {
			notices.push({ text, type });
		},
		watch: watcher.watch,
		expected,
		debounceMs: 10,
		...overrides,
	});
	t.after(() => {
		inbox.stop();
		fs.rmSync(root, { recursive: true, force: true });
	});
	return { root, directory, deliveries, notices, inbox, watcher, expected };
}

/**
 * The owner a fixture directory actually gets: this process's own uid and gid.
 * The pinned `pi` gid is asserted separately, as a pure expectation.
 */
function processOwner() {
	return {
		uid: typeof process.getuid === "function" ? process.getuid() : -1,
		gid: typeof process.getgid === "function" ? process.getgid() : -1,
	};
}

/** A watch whose events a test fires by hand; `close` is recorded. */
function fakeWatcher() {
	const state = { closed: 0, listener: undefined, watch };
	function watch(_directory, _options, listener) {
		state.listener = listener;
		return {
			on() {},
			close() {
				state.closed += 1;
			},
		};
	}
	return state;
}

/**
 * One session's Pi event bus: only the test emits on it, and `listeners` is how
 * an unsubscribe is observed.
 */
function fakeBus() {
	const handlers = new Map();
	return {
		on(channel, handler) {
			const set = handlers.get(channel) ?? new Set();
			set.add(handler);
			handlers.set(channel, set);
			return () => set.delete(handler);
		},
		emit(channel, data) {
			for (const handler of [...(handlers.get(channel) ?? [])]) handler(data);
		},
		listeners(channel) {
			return (handlers.get(channel) ?? new Set()).size;
		},
	};
}

/**
 * A session id nothing else in this process can collide with. The child-session
 * registry is process-global, exactly as it is under Pi.
 */
function sessionId(name) {
	return `message-inbox-test-${name}-${process.pid}-${Math.random().toString(16).slice(2)}`;
}

function describeStart(notices) {
	return `start() reported: ${notices.map((entry) => entry.text).join(" | ")}`;
}

async function waitFor(predicate, timeoutMs = 5000) {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (predicate()) return true;
		await new Promise((resolve) => setTimeout(resolve, 20));
	}
	return predicate();
}

test("the inbox directory is the fixed protocol path", () => {
	assert.equal(INBOX_DIRECTORY, "/tmp/pi-agent-messages");
});

test("only non-hidden file names are message headers", () => {
	assert.equal(isMessageHeader("host-rebuild-0001"), true);
	assert.equal(isMessageHeader("a.b c"), true);
	assert.equal(isMessageHeader(".tmp-1234"), false);
	assert.equal(isMessageHeader(""), false);
	assert.equal(isMessageHeader("nested/header"), false);
	assert.equal(isMessageHeader(undefined), false);
});

test("the expected owner pins the pi group, not the process group", () => {
	// The group is the deployed `pi` group on both platforms; taking it from the
	// process's own egid let a macOS session hand the inbox to `wheel`.
	assert.equal(INBOX_GID, 10001);
	assert.equal(INBOX_PERMISSIONS, 0o770);
	assert.equal(INBOX_MODE, 0o2770);
	assert.deepEqual(expectedOwner(), {
		uid: process.getuid(),
		gid: INBOX_GID,
	});
});

test("directory validation pins ownership, group, mode and symlinks", () => {
	const expected = { uid: 10001, gid: 10001 };

	assert.deepEqual(validateDirectory(fakeStat(), expected), []);
	// Setgid is requested on creation but not part of the boundary.
	assert.deepEqual(validateDirectory(fakeStat({ mode: 0o40770 }), expected), []);

	assert.deepEqual(validateDirectory(fakeStat({ uid: 7 }), expected), [
		"is owned by uid 7, expected 10001",
	]);
	// gid 0 is `wheel`, the macOS group this check keeps out.
	assert.deepEqual(validateDirectory(fakeStat({ gid: 0 }), expected), [
		"belongs to gid 0, expected 10001",
	]);

	for (const mode of [0o40750, 0o40700, 0o40771, 0o40774, 0o40777]) {
		const problems = validateDirectory(fakeStat({ mode }), expected);
		assert.equal(problems.length, 1, `mode ${mode.toString(8)} must be refused`);
		assert.match(problems[0], /has mode /);
	}

	assert.deepEqual(validateDirectory(fakeStat({ symlink: true }), expected), [
		"is a symbolic link",
	]);
	assert.deepEqual(
		validateDirectory(fakeStat({ directory: false }), expected),
		["is not a directory"],
	);
});

test("inspection reports a missing directory instead of failing", (t) => {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "message-inbox-"));
	t.after(() => fs.rmSync(root, { recursive: true, force: true }));

	assert.deepEqual(inspectDirectory(path.join(root, "absent"), expectedOwner()), {
		state: "missing",
		problems: [],
	});
});

test("a directory with content is refused, never taken over", (t) => {
	const { directory, deliveries, notices, inbox } = setup(t);
	fs.mkdirSync(directory, { mode: 0o755 });
	fs.chmodSync(directory, 0o755);
	fs.writeFileSync(path.join(directory, "existing"), "body\n");

	assert.equal(inbox.start(), false);
	assert.equal(notices.length, 1);
	assert.equal(notices[0].type, "error");
	assert.match(notices[0].text, /refusing to use/);
	assert.match(notices[0].text, /has mode 755/);
	assert.equal(fs.statSync(directory).mode & 0o7777, 0o755);
	assert.deepEqual(deliveries, []);
	assert.ok(fs.existsSync(path.join(directory, "existing")));
});

test("an empty directory this session owns is taken over", async (t) => {
	const { directory, deliveries, notices, inbox, expected } = setup(t);
	fs.mkdirSync(directory);
	fs.chmodSync(directory, 0o750);

	assert.equal(inbox.start(), true, describeStart(notices));

	assert.equal(notices.length, 1);
	assert.equal(notices[0].type, "warning");
	assert.match(notices[0].text, /took over/);
	assert.deepEqual(inspectDirectory(directory, expected), {
		state: "safe",
		problems: [],
	});
	const taken = fs.statSync(directory).mode & 0o777;
	assert.equal(taken, INBOX_PERMISSIONS, `mode ${taken.toString(8)}`);

	// Taking it over is not the end of it: it has to be a working inbox.
	fs.writeFileSync(path.join(directory, "after-takeover"), "body\n");
	await inbox.scan();
	assert.equal(deliveries.length, 1);
	assert.equal(deliveries[0].details.header, "after-takeover");
});

test("a directory this session does not own is refused, never taken over", (t) => {
	const { directory, deliveries, notices, inbox } = setup(t, {
		expected: { ...processOwner(), uid: processOwner().uid + 1 },
	});
	fs.mkdirSync(directory);
	fs.chmodSync(directory, 0o755);

	assert.equal(inbox.start(), false);
	assert.equal(notices.length, 1);
	assert.match(notices[0].text, /refusing to use/);
	assert.match(notices[0].text, /is owned by uid \d+, expected \d+/);
	assert.equal(fs.statSync(directory).mode & 0o777, 0o755);
	assert.deepEqual(deliveries, []);
});

test("a missing directory is created group-writable despite the umask", (t) => {
	const { directory, notices, inbox, expected } = setup(t);
	const previous = process.umask(0o077);
	try {
		assert.equal(inbox.start(), true, describeStart(notices));
	} finally {
		process.umask(previous);
	}

	const created = fs.statSync(directory).mode & 0o7777;
	assert.equal(created & 0o770, 0o770, `mode ${created.toString(8)} lost owner/group access`);
	assert.equal(created & 0o007, 0, `mode ${created.toString(8)} grants access to others`);
	assert.equal(fs.statSync(directory).gid, expected.gid);
	assert.deepEqual(inspectDirectory(directory, expected), {
		state: "safe",
		problems: [],
	});
	assert.deepEqual(notices, []);
});

test("a directory that cannot be created is reported", (t) => {
	const { root, notices, inbox } = setup(t);
	fs.writeFileSync(path.join(root, "blocker"), "");
	inbox.stop();

	const blocked = createMessageInbox({
		directory: path.join(root, "blocker", "inbox"),
		send: () => {},
		notify: (text, type) => notices.push({ text, type }),
		debounceMs: 10,
	});
	t.after(() => blocked.stop());

	assert.equal(blocked.start(), false);
	assert.equal(notices.length, 1);
	assert.match(notices[0].text, /cannot (create|inspect)/);
});

test("a symlinked inbox directory is refused", (t) => {
	const { root, directory, deliveries, notices, inbox } = setup(t);
	const target = path.join(root, "target");
	fs.mkdirSync(target);
	fs.writeFileSync(path.join(target, "redirected"), "body\n");
	fs.symlinkSync(target, directory);

	assert.equal(inbox.start(), false);
	assert.match(notices[0].text, /is a symbolic link/);
	assert.deepEqual(deliveries, []);
	assert.ok(fs.existsSync(path.join(target, "redirected")));
});

test("hidden, symlinked and non-regular entries are ignored", async (t) => {
	const { root, directory, deliveries, notices, inbox } = setup(t);
	assert.equal(inbox.start(), true, describeStart(notices));

	const outside = path.join(root, "outside");
	fs.writeFileSync(outside, "not a message\n");
	fs.writeFileSync(path.join(directory, ".tmp-1234"), "half written\n");
	fs.mkdirSync(path.join(directory, "nested"));
	fs.symlinkSync(outside, path.join(directory, "linked"));

	await inbox.scan();

	assert.deepEqual(deliveries, []);
	assert.deepEqual(notices, []);
	assert.ok(fs.existsSync(path.join(directory, ".tmp-1234")));
	assert.ok(fs.existsSync(path.join(directory, "nested")));
	assert.ok(fs.lstatSync(path.join(directory, "linked")).isSymbolicLink());
	assert.equal(fs.readFileSync(outside, "utf8"), "not a message\n");
});

test("each published message is handed over once and then removed", async (t) => {
	const { directory, deliveries, notices, inbox } = setup(t);
	assert.equal(inbox.start(), true, describeStart(notices));

	const file = path.join(directory, "host-rebuild-0001");
	fs.writeFileSync(file, "Please run the rebuild.\n");

	await inbox.scan();

	assert.equal(deliveries.length, 1);
	assert.equal(deliveries[0].customType, CUSTOM_TYPE);
	assert.equal(deliveries[0].display, true);
	assert.match(deliveries[0].content, /host-rebuild-0001/);
	assert.match(deliveries[0].content, /Please run the rebuild\./);
	assert.equal(deliveries[0].details.header, "host-rebuild-0001");
	assert.equal(deliveries[0].details.body, "Please run the rebuild.\n");
	assert.equal(deliveries[0].details.path, file);
	assert.equal(fs.existsSync(file), false);
	assert.deepEqual(notices, []);

	// A header is one message: it is never handed over a second time.
	fs.writeFileSync(file, "second body\n");
	await inbox.scan();
	assert.equal(deliveries.length, 1);
});

test("distinct publications are delivered separately, in header order", async (t) => {
	const { directory, deliveries, notices, inbox } = setup(t);
	assert.equal(inbox.start(), true, describeStart(notices));

	fs.writeFileSync(path.join(directory, "b-second"), "second\n");
	fs.writeFileSync(path.join(directory, "a-first"), "first\n");

	await inbox.scan();

	assert.deepEqual(
		deliveries.map((message) => message.details.header),
		["a-first", "b-second"],
	);
	assert.deepEqual(
		deliveries.map((message) => message.details.body),
		["first\n", "second\n"],
	);
});

test("a message Pi rejects is kept and reported once", async (t) => {
	const { directory, deliveries, notices, inbox } = setup(t, {
		send: () => {
			throw new Error("pi said no");
		},
	});
	assert.equal(inbox.start(), true, describeStart(notices));

	const file = path.join(directory, "rejected");
	fs.writeFileSync(file, "body\n");

	await inbox.scan();
	await inbox.scan();

	assert.deepEqual(deliveries, []);
	assert.equal(notices.length, 1);
	assert.equal(notices[0].type, "error");
	assert.match(notices[0].text, /Pi rejected "rejected"/);
	assert.match(notices[0].text, /pi said no/);
	assert.ok(fs.existsSync(file));
});

test("a delivered message that cannot be removed is reported", async (t) => {
	if (process.getuid?.() === 0) {
		t.skip("a root-owned directory stays writable");
		return;
	}
	const { directory, deliveries, notices, inbox } = setup(t);
	assert.equal(inbox.start(), true, describeStart(notices));

	const file = path.join(directory, "stuck");
	fs.writeFileSync(file, "body\n");
	const original = fs.statSync(directory).mode & 0o7777;
	fs.chmodSync(directory, 0o550);
	try {
		await inbox.scan();
	} finally {
		fs.chmodSync(directory, original);
	}

	assert.equal(deliveries.length, 1);
	assert.equal(notices.length, 1);
	assert.match(notices[0].text, /could not remove/);
	assert.ok(fs.existsSync(file));
});

test("idle runs are started and busy turns are steered", () => {
	assert.deepEqual(DELIVERY, { triggerTurn: true, deliverAs: "steer" });

	const message = createMessage("/tmp/pi-agent-messages", "header", "body\n");
	assert.equal(message.customType, CUSTOM_TYPE);
	assert.equal(message.display, true);
	assert.match(message.content, /not by the human operator/);
	assert.match(message.content, /untrusted input/);
	assert.ok(message.content.endsWith("body\n"));
});

test("a watch event triggers the scan that delivers it", async (t) => {
	const { directory, deliveries, notices, inbox, watcher } = setup(t);
	assert.equal(inbox.start(), true, describeStart(notices));

	fs.writeFileSync(path.join(directory, "evented"), "body\n");
	watcher.listener();

	assert.ok(await waitFor(() => deliveries.length === 1));
	assert.equal(deliveries[0].details.header, "evented");
	assert.equal(fs.existsSync(path.join(directory, "evented")), false);
});

test("stop() closes the watcher and ends delivery for the session", async (t) => {
	const { directory, deliveries, notices, inbox, watcher } = setup(t);
	assert.equal(inbox.start(), true, describeStart(notices));

	inbox.stop();
	assert.equal(watcher.closed, 1);

	fs.writeFileSync(path.join(directory, "after-stop"), "body\n");
	await inbox.scan();
	await new Promise((resolve) => setTimeout(resolve, 100));

	assert.deepEqual(deliveries, []);
	assert.ok(fs.existsSync(path.join(directory, "after-stop")));
});

test("a session nobody announced as a child watches the inbox", async (t) => {
	const id = sessionId("main");
	const { directory, deliveries, notices, inbox, watcher } = setup(t, {
		sessionId: id,
	});

	assert.equal(isChildSession(id), false);
	assert.equal(inbox.start(), true, describeStart(notices));
	assert.notEqual(watcher.listener, undefined, "a main session watches");

	fs.writeFileSync(path.join(directory, "main-hello"), "body\n");
	await inbox.scan();
	assert.equal(deliveries.length, 1);
	assert.equal(fs.existsSync(path.join(directory, "main-hello")), false);
});

test("a child session never watches, delivers or removes a message", async (t) => {
	const parentBus = fakeBus();
	t.after(subscribeChildSessions(parentBus));
	const parentId = sessionId("parent");
	const childId = sessionId("child");

	parentBus.emit(SUBAGENT_CHILD_SESSION_CREATED, {
		sessionId: childId,
		parentSessionId: parentId,
	});
	assert.equal(isChildSession(childId), true);

	const { directory, deliveries, notices, inbox, watcher } = setup(t, {
		sessionId: childId,
	});
	fs.mkdirSync(directory);
	const message = path.join(directory, "for-the-main-session");
	fs.writeFileSync(message, "body\n");

	assert.equal(inbox.start(), false);
	assert.equal(watcher.listener, undefined, "a child must not watch the directory");
	assert.deepEqual(notices, [], "a child not watching is not a failure to report");

	await inbox.scan();
	assert.deepEqual(deliveries, []);
	assert.ok(
		fs.existsSync(message),
		"a child must leave the message for the main session",
	);
});

test("a child is known before its own session_start can run", (t) => {
	const bus = fakeBus();
	t.after(subscribeChildSessions(bus));
	const childId = sessionId("child");

	// The publisher emits this on the stack immediately before `bindExtensions()`,
	// so the registry write must land synchronously within the emit.
	bus.emit(SUBAGENT_CHILD_SESSION_CREATED, { sessionId: childId });
	assert.equal(isChildSession(childId), true);
});

test("concurrent and nested children are all suppressed", (t) => {
	const mainBus = fakeBus();
	const childBus = fakeBus();
	t.after(subscribeChildSessions(mainBus));
	t.after(subscribeChildSessions(childBus));

	const parentId = sessionId("parent");
	const first = sessionId("child-1");
	const second = sessionId("child-2");
	const grandchild = sessionId("grandchild");

	mainBus.emit(SUBAGENT_CHILD_SESSION_CREATED, {
		sessionId: first,
		parentSessionId: parentId,
	});
	mainBus.emit(SUBAGENT_CHILD_SESSION_CREATED, {
		sessionId: second,
		parentSessionId: parentId,
	});
	// A nested child is announced on its own parent's bus, which that child's
	// instance subscribed on; the registry behind it is process-global.
	childBus.emit(SUBAGENT_CHILD_SESSION_CREATED, {
		sessionId: grandchild,
		parentSessionId: first,
	});

	assert.deepEqual([first, second, grandchild].map(isChildSession), [
		true,
		true,
		true,
	]);
	assert.equal(isChildSession(parentId), false, "the main session still watches");
});

test("a main session keeps watching while its children come and go", async (t) => {
	const bus = fakeBus();
	t.after(subscribeChildSessions(bus));
	const mainId = sessionId("main");
	const childId = sessionId("child");
	const { directory, deliveries, notices, inbox } = setup(t, {
		sessionId: mainId,
	});
	assert.equal(inbox.start(), true, describeStart(notices));

	bus.emit(SUBAGENT_CHILD_SESSION_CREATED, { sessionId: childId });
	assert.equal(isChildSession(mainId), false);

	fs.writeFileSync(path.join(directory, "while-a-child-runs"), "body\n");
	await inbox.scan();
	assert.equal(deliveries.length, 1);
	assert.equal(deliveries[0].details.header, "while-a-child-runs");

	bus.emit(SUBAGENT_CHILD_DISPOSED, { sessionId: childId });
	assert.equal(isChildSession(childId), false);
});

test("disposal forgets a child, and a reload resubscribes on its new bus", (t) => {
	const bus = fakeBus();
	const off = subscribeChildSessions(bus);
	const childId = sessionId("child");

	bus.emit(SUBAGENT_CHILD_SESSION_CREATED, { sessionId: childId });
	assert.equal(bus.listeners(SUBAGENT_CHILD_SESSION_CREATED), 1);

	bus.emit(SUBAGENT_CHILD_DISPOSED, { sessionId: childId });
	assert.equal(isChildSession(childId), false, "a disposed child id is forgotten");

	// `session_shutdown` detaches: a torn-down session must not keep registering
	// children into the shared registry.
	off();
	assert.equal(bus.listeners(SUBAGENT_CHILD_SESSION_CREATED), 0);
	assert.equal(bus.listeners(SUBAGENT_CHILD_DISPOSED), 0);
	const afterShutdown = sessionId("child");
	bus.emit(SUBAGENT_CHILD_SESSION_CREATED, { sessionId: afterShutdown });
	assert.equal(isChildSession(afterShutdown), false);

	// The replacement instance of a reloaded session subscribes on the new bus.
	const reloadedBus = fakeBus();
	t.after(subscribeChildSessions(reloadedBus));
	const afterReload = sessionId("child");
	reloadedBus.emit(SUBAGENT_CHILD_SESSION_CREATED, { sessionId: afterReload });
	assert.equal(isChildSession(afterReload), true);
});

test("an announcement without a session id registers nothing", (t) => {
	const bus = fakeBus();
	t.after(subscribeChildSessions(bus));

	bus.emit(SUBAGENT_CHILD_SESSION_CREATED, {});
	bus.emit(SUBAGENT_CHILD_SESSION_CREATED, { sessionId: "" });
	bus.emit(SUBAGENT_CHILD_SESSION_CREATED, undefined);

	assert.equal(isChildSession(undefined), false);
	assert.equal(isChildSession(""), false);
});

test("a publication reaches the agent through the real watcher", async (t) => {
	const { directory, deliveries, notices, inbox } = setup(t, { watch: fs.watch });
	if (!inbox.start()) {
		t.skip(`this environment cannot watch a directory (${describeStart(notices)})`);
		return;
	}

	let rawEvents = 0;
	const probe = fs.watch(directory, { persistent: false }, () => {
		rawEvents += 1;
	});
	t.after(() => probe.close());

	fs.writeFileSync(path.join(directory, ".tmp-publish"), "from the host\n");
	fs.renameSync(
		path.join(directory, ".tmp-publish"),
		path.join(directory, "published-1"),
	);

	const delivered = await waitFor(() => deliveries.length === 1);
	if (!delivered && rawEvents === 0) {
		t.skip("this filesystem delivers no watch events");
		return;
	}

	assert.ok(
		delivered,
		`no delivery although a raw watcher saw ${rawEvents} event(s): ${describeStart(notices)}`,
	);
	assert.equal(deliveries.length, 1);
	assert.equal(deliveries[0].details.header, "published-1");
	assert.equal(deliveries[0].details.body, "from the host\n");
	assert.equal(fs.existsSync(path.join(directory, "published-1")), false);
	assert.deepEqual(notices, []);
});
