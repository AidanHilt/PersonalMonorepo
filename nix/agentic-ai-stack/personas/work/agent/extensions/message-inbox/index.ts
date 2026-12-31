import type {
	ExtensionAPI,
	ExtensionContext,
} from "@earendil-works/pi-coding-agent";

import {
	createMessageInbox,
	DELIVERY,
	INBOX_DIRECTORY,
	subscribeChildSessions,
} from "./inbox.mjs";

type Inbox = ReturnType<typeof createMessageInbox>;

function report(
	ctx: ExtensionContext,
	text: string,
	type: "info" | "warning" | "error",
): void {
	if (ctx.hasUI) ctx.ui.notify(text, type);
	else console.error(text);
}

export default function (pi: ExtensionAPI) {
	let inbox: Inbox | undefined;
	let unsubscribe: (() => void) | undefined;

	// Only a main session watches the inbox. A subagent child is announced on
	// its parent's bus before it binds extensions, so this is subscribed for
	// every session, child sessions included: a child's own children are
	// announced on that child's bus, and they are equally unentitled to watch.
	// Subscribed here, not only at `session_start`, so nothing announced between
	// binding and the first event is missed.
	function observeChildren(): void {
		if (unsubscribe !== undefined) return;
		unsubscribe = subscribeChildSessions(pi.events);
	}

	observeChildren();

	pi.on("session_start", async (_event, ctx) => {
		observeChildren();
		inbox?.stop();
		const current = createMessageInbox({
			directory: INBOX_DIRECTORY,
			sessionId: ctx.sessionManager.getSessionId(),
			send: async (message) => {
				await pi.sendMessage(message, DELIVERY);
			},
			notify: (text, type) => report(ctx, text, type),
		});
		inbox = current;
		current.start();
	});

	pi.on("session_shutdown", async () => {
		unsubscribe?.();
		unsubscribe = undefined;
		inbox?.stop();
		inbox = undefined;
	});
}
