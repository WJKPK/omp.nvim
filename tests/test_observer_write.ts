import { createHash } from "node:crypto";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import type { Socket } from "node:net";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import { Bridge } from "../src/bridge.ts";
import { Observer } from "../src/observer.ts";

function revision(text: string) {
	return createHash("sha256").update(text).digest("hex");
}
function fail(message: string): never {
	throw new Error(message);
}

const root = fs.mkdtempSync(path.join(os.tmpdir(), "omp-nvim-write-test-"));
const file = path.join(root, "file.txt");
const events: Record<string, unknown>[] = [];
try {
	fs.writeFileSync(file, "before");
	const observer = new Observer(root, (event) =>
		events.push(event as Record<string, unknown>),
	);
	observer.ready = true;
	observer.files.set(file, { text: "before", mode: fs.statSync(file).mode });
	observer.writeStarted(1, file, revision("before"));
	fs.writeFileSync(file, "after");
	observer.writeFinished(1, file, revision("before"), revision("after"));
	if (events.length !== 1) fail(`expected one change, got ${events.length}`);
	const userChange = events[0];
	if (
		userChange?.type !== "change" ||
		userChange.origin !== "user" ||
		userChange.old !== "before" ||
		userChange.new !== "after"
	)
		fail("verified write did not retain the change fields and user origin");
	observer.change(file, true);
	if (events.length !== 1) fail("verified write was reported again by the observer");
	observer.close();
	fs.writeFileSync(file, "before");
	const protocolEvents: Record<string, unknown>[] = [];
	const protocolObserver = new Observer(root, (event) =>
		protocolEvents.push(event as Record<string, unknown>),
	);
	protocolObserver.ready = true;
	protocolObserver.files.set(file, {
		text: "before",
		mode: fs.statSync(file).mode,
	});
	const sessionManager = { getSessionId: () => "write-session" };
	const bridge = new Bridge(
		{} as unknown as ExtensionAPI,
		{ sessionManager } as unknown as ExtensionContext,
	);
	const socket = {} as Socket;
	bridge.client = socket;
	bridge.observer = protocolObserver;
	bridge.enabled = true;
	const started = {
		type: "write_started",
		session: "write-session",
		file,
		operation: 3,
		before: revision("before"),
	};
	bridge.receive(started, socket);
	fs.writeFileSync(file, "protocol");
	bridge.receive(
		{
			...started,
			type: "write_finished",
			after: revision("protocol"),
		},
		socket,
	);
	if (
		protocolEvents.length !== 1 ||
		protocolEvents[0]?.origin !== "user" ||
		protocolEvents[0]?.new !== "protocol"
	)
		fail("bridge did not route the immediate write protocol to the observer");
	bridge.receive({ ...started, session: "stale-session" }, socket);
	if (protocolEvents.length !== 1)
		fail("bridge accepted an immediate write from a stale session");
	protocolObserver.close();

	fs.writeFileSync(file, "before");
	const concurrentEvents: Record<string, unknown>[] = [];
	const concurrent = new Observer(root, (event) =>
		concurrentEvents.push(event as Record<string, unknown>),
	);
	concurrent.ready = true;
	concurrent.files.set(file, { text: "before", mode: fs.statSync(file).mode });
	concurrent.begin("agent-write", "write", { path: file });
	concurrent.writeStarted(2, file, revision("before"));
	fs.writeFileSync(file, "raced");
	concurrent.writeFinished(2, file, revision("before"), revision("raced"));
	if (concurrentEvents.some((event) => event.origin === "user"))
		fail("concurrent agent write was attributed to the user");
	concurrent.end("agent-write");
	if (
		concurrentEvents.length !== 1 ||
		concurrentEvents[0]?.issue !== "unattributed write"
	)
		fail("concurrent write did not produce one conservative observer report");
	concurrent.close();
	fs.writeFileSync(file, "raced");
	const orphanEvents: Record<string, unknown>[] = [];
	const orphan = new Observer(root, (event) =>
		orphanEvents.push(event as Record<string, unknown>),
	);
	orphan.ready = true;
	orphan.files.set(file, { text: "raced", mode: fs.statSync(file).mode });
	orphan.writeStarted(4, file, revision("raced"));
	fs.writeFileSync(file, "orphaned-save");
	if (!orphan.busy(file)) fail("orphaned write was not reserved before expiry");
	orphan.expireWrite(4);
	if (orphan.busy(file)) fail("orphaned write reservation did not expire");
	if (
		orphanEvents.length !== 1 ||
		orphanEvents[0]?.issue !== "unattributed write" ||
		orphanEvents[0]?.new !== "orphaned-save"
	)
		fail("orphaned write did not reconcile as one unattributed change");
	orphan.writeFinished(
		4,
		file,
		revision("raced"),
		revision("orphaned-save"),
	);
	if (orphanEvents.length !== 1)
		fail("late write-finished duplicated the orphan reconciliation");
	orphan.close();
} finally {
	fs.rmSync(root, { recursive: true, force: true });
}

console.log("PASS: observer immediate write attribution tests passed");
