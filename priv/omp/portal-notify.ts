/**
 * Portal's notify_phone tool for omp.
 *
 * The agent calls it to notify the user's phone. Each call writes one JSON
 * file into the spool directory (~/.config/portal/notify/, or
 * $PORTAL_NOTIFY_DIR). `mix portal.host` on this Mac reads and deletes the
 * files, then pushes each note to the paired phones (Portal).
 *
 * Load it with an `extensions:` entry in omp's config.yml that points at
 * this file. Sessions Portal starts load it on their own.
 */
import { mkdir, rename, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { randomUUID } from "node:crypto";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

const MAX_TITLE = 200;
const MAX_MESSAGE = 2000;

function clip(text: string, max: number): string {
	const chars = Array.from(text.trim());
	return chars.length > max ? `${chars.slice(0, max - 1).join("")}…` : chars.join("");
}

export default function (pi: ExtensionAPI) {
	const z = pi.zod;

	pi.registerTool({
		name: "notify_phone",
		label: "Notify phone",
		description: [
			"Send a short notification to the user's phone (Portal), through the Portal host on this computer.",
			"Use it when the user asked to be pinged or notified, when a long task finished and the user may be away,",
			"or when you need the user's answer or approval and they may not be at the computer.",
			"Don't use it for routine progress. Write one or two plain sentences: what finished, or what you need.",
		].join(" "),
		parameters: z.object({
			message: z.string().describe("What to tell the user: what finished, or what you need from them"),
			title: z.string().optional().describe("Optional short title; the session's title by default"),
		}),

		async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
			const message = clip(params.message ?? "", MAX_MESSAGE);
			if (message === "") {
				return { content: [{ type: "text", text: "Nothing sent: the message is empty." }], details: {} };
			}

			const title = params.title ? clip(params.title, MAX_TITLE) : undefined;
			const dir = process.env.PORTAL_NOTIFY_DIR || join(homedir(), ".config", "portal", "notify");
			const name = `${Date.now()}-${randomUUID()}.json`;
			const note = {
				v: 1,
				sid: ctx.sessionManager.getSessionId(),
				cwd: ctx.cwd,
				title,
				message,
				at: Date.now(),
			};

			await mkdir(dir, { recursive: true, mode: 0o700 });
			// Written under another name first, so the host never reads half a note.
			const tmp = join(dir, `.${name}.tmp`);
			await writeFile(tmp, JSON.stringify(note), { mode: 0o600 });
			await rename(tmp, join(dir, name));

			return {
				content: [
					{
						type: "text",
						text: "Queued for the phone. Portal's host on this computer pushes it if it is running.",
					},
				],
				details: { title, message },
			};
		},
	});
}
