/**
 * Behaviour of the message inbox (config/agent/extensions/message-inbox).
 *
 * Everything here runs against a real temporary directory and an injected
 * watcher, so no case depends on the filesystem delivering watch events. The
 * last case drives the real `fs.watch` through the protocol's
 * hidden-tempfile-then-rename sequence and skips where the filesystem delivers
 * no watch events at all. See nix/agentic-ai-stack/README.md, "Message inbox".
 *
 * The directory cases pin the permissions a real inbox needs: the pinned `pi`
 * gid, owner and group `rwx` with no access for others, setgid optional, and a
 * takeover only ever of an empty directory the session owns. A harness cannot
 * create a directory in the `pi` group, so it injects the owner the filesystem
 * really produces (`processOwner`) and the pinned gid is asserted on its own.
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
	isMessageHeader,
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
 * A harness cannot create a directory in the `pi` group, so it injects the
 * owner the filesystem will really produce and the group/mode rules are
 * exercised against that (the pinned `pi` gid is asserted separately, as a
 * pure expectation).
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
	// process's own egid is what let a macOS session hand the inbox to `wheel`.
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
	// Setgid is requested on creation but is not part of the boundary: a
	// directory that stores the permission bits without it is still usable.
	assert.deepEqual(validateDirectory(fakeStat({ mode: 0o40770 }), expected), []);

	assert.deepEqual(validateDirectory(fakeStat({ uid: 7 }), expected), [
		"is owned by uid 7, expected 10001",
	]);
	// gid 0 is `wheel`, the macOS group this check exists to keep out.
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
