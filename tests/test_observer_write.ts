import { createHash } from "node:crypto";
import * as fs from "node:fs";
import type { Socket } from "node:net";
import * as os from "node:os";
import * as path from "node:path";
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
	if (events.length !== 1)
		fail("verified write was reported again by the observer");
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
	orphan.writeFinished(4, file, revision("raced"), revision("orphaned-save"));
	if (orphanEvents.length !== 1)
		fail("late write-finished duplicated the orphan reconciliation");
	orphan.close();

	const earlyEvents: Record<string, unknown>[] = [];
	const early = new Observer(root, (event) =>
		earlyEvents.push(event as Record<string, unknown>),
	);
	early.writeStarted(5, file, revision("before"));
	fs.writeFileSync(file, "early-save");
	early.writeFinished(5, file, revision("before"), revision("early-save"));
	if (earlyEvents.length !== 0)
		fail("write before initial inventory was reported as unattributed");
	if (early.files.get(file)?.text !== "early-save")
		fail("write before initial inventory did not adopt the saved revision");
	early.close();

	const watchRoot = path.join(root, "watch");
	const watchedFile = path.join(watchRoot, "src", "a.txt");
	const buildFile = path.join(watchRoot, "build", "ignored.txt");
	fs.mkdirSync(path.join(watchRoot, "src"), { recursive: true });
	fs.mkdirSync(path.join(watchRoot, "build"), { recursive: true });
	fs.writeFileSync(watchedFile, "a");
	fs.writeFileSync(buildFile, "ignored");
	const watchEvents: Record<string, unknown>[] = [];
	const watching = new Observer(watchRoot, (event) =>
		watchEvents.push(event as Record<string, unknown>),
	);
	const waitFor = async (check: () => boolean, what: string) => {
		const deadline = Date.now() + 3000;
		while (!check()) {
			if (Date.now() >= deadline) fail(`timed out waiting for ${what}`);
			await Bun.sleep(20);
		}
	};
	await watching.start();
	fs.writeFileSync(watchedFile, "changed");
	await waitFor(() => watchEvents.length >= 1, "nested directory watcher");
	const watchedChange = watchEvents[0];
	if (
		watchedChange?.type !== "change" ||
		watchedChange.file !== watchedFile ||
		watchedChange.old !== "a" ||
		watchedChange.new !== "changed" ||
		watchedChange.issue !== "unattributed write"
	)
		fail("nested directory change was not reported");
	const createdDir = path.join(watchRoot, "src", "new");
	const createdFile = path.join(createdDir, "b.txt");
	fs.mkdirSync(createdDir);
	fs.writeFileSync(createdFile, "b");
	await waitFor(
		() => watchEvents.some((event) => event.file === createdFile),
		"watcher for newly created directory",
	);
	const beforeIgnored = watchEvents.length;
	fs.writeFileSync(buildFile, "still ignored");
	await Bun.sleep(150);
	if (watchEvents.length !== beforeIgnored)
		fail("skipped directory produced watcher events");
	watching.close();
} finally {
	fs.rmSync(root, { recursive: true, force: true });
}

console.log("PASS: observer write attribution and watcher tests passed");
