import type {
	ExtensionAPI,
	ExtensionContext,
} from "@earendil-works/pi-coding-agent";

import {
	createMessageInbox,
	DELIVERY,
	INBOX_DIRECTORY,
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

	pi.on("session_start", async (_event, ctx) => {
		inbox?.stop();
		const current = createMessageInbox({
			directory: INBOX_DIRECTORY,
			send: async (message) => {
				await pi.sendMessage(message, DELIVERY);
			},
			notify: (text, type) => report(ctx, text, type),
		});
		inbox = current;
		current.start();
	});

	pi.on("session_shutdown", async () => {
		inbox?.stop();
		inbox = undefined;
	});
}
