import { createHash } from "node:crypto";
import * as fs from "node:fs";
import * as path from "node:path";

const skip =
	/(^|\/)(\.git|\.hg|\.svn|node_modules|target|dist|build|\.venv|__pycache__|\.cache|\.direnv|vendor)(\/|$)/;
const limit = 512 * 1024;
type Snapshot = {
	text: string | false;
	mode: number;
	issue?: string;
	hash?: string;
};
const absent: Snapshot = { text: false, mode: 0 };
function snapshot(file: string): Snapshot {
	try {
		const st = fs.lstatSync(file);
		if (!st.isFile() || st.nlink !== 1 || st.size > limit)
			return {
				text: false,
				mode: st.mode,
				issue: "unsupported type, links or size",
				hash: `${st.ino}:${st.size}:${st.ctimeMs}`,
			};
		const bytes = fs.readFileSync(file);
		const text = bytes.toString();
		if (text.includes("\0") || !Buffer.from(text).equals(bytes))
			return {
				text: false,
				mode: st.mode,
				issue: "binary",
				hash: createHash("sha256").update(bytes).digest("hex"),
			};
		return { text, mode: st.mode };
	} catch (e) {
		return (e as NodeJS.ErrnoException).code === "ENOENT"
			? absent
			: { ...absent, issue: "unreadable" };
	}
}
function targets(name: string, input: Record<string, unknown>) {
	const names = new Set<string>();
	if (name === "write" || name === "edit") {
		if (typeof input.path === "string") names.add(input.path);
		if (Array.isArray(input.edits))
			for (const edit of input.edits)
				if (typeof edit?.rename === "string") names.add(edit.rename);
		if (typeof input.input === "string")
			for (const match of input.input.matchAll(
				/^(?:\[([^\]\n]+?)(?:#[A-Fa-f0-9]{4})?\]|\*\*\* (?:Update File|Delete File|Add File|Move to): (.+))$/gm,
			))
				names.add(match[1] ?? match[2] ?? "");
	}
	return names;
}

// Inventory before tools; reconcile once more after opaque commands.
export class Observer {
	root: string;
	emit: (data: object) => void;
	files = new Map<string, Snapshot>();
	calls = new Map<string, Set<string>>();
	ambiguous = new Set<string>();
	dirty = new Set<string>();
	reserved: string | undefined;
	watch?: fs.FSWatcher;
	timer: Timer | undefined;
	git = false;
	running = false;
	closed = false;
	budget = 64 * 1024 * 1024;
	constructor(root: string, emit: (data: object) => void) {
		this.root = fs.realpathSync(root);
		this.emit = emit;
	}
	reconcile = false;
	ready = false;
	allowed(file: string) {
		const rel = path.relative(this.root, file);
		if (
			!rel ||
			rel.startsWith("../") ||
			rel === ".." ||
			skip.test(rel) ||
			rel.includes("\n")
		)
			return false;
		let parent = path.dirname(file);
		while (parent !== this.root) {
			try {
				return fs.realpathSync(parent) === parent;
			} catch {
				if (fs.existsSync(parent)) return false;
				parent = path.dirname(parent);
			}
		}
		return true;
	}
	ignored(file: string) {
		return (
			this.git &&
			!this.files.has(file) &&
			Bun.spawnSync(["git", "check-ignore", "-q", "--", file], {
				cwd: this.root,
			}).exitCode !== 1
		);
	}
	async start() {
		this.running = true;
		try {
			this.watch = fs.watch(this.root, { recursive: true }, (_, name) => {
				if (!name || skip.test(name)) return;
				const file = path.resolve(this.root, name);
				this.dirty.add(file);
				if (!this.timer) this.timer = setTimeout(() => this.flush(), 100);
			});
			this.watch.on("error", () =>
				this.emit({
					type: "warning",
					message: "Workspace watcher failed; only tool snapshots reliable",
				}),
			);
		} catch {
			this.emit({
				type: "warning",
				message: "No recursive filesystem watcher",
			});
		}
		await this.inventory(false);
		this.ready = true;
	}
	async inventory(final: boolean) {
		const missing = final ? new Set(this.files.keys()) : undefined;
		const git = Bun.which("git");
		let paths: AsyncIterable<string> | string[] | undefined;
		if (git) {
			const proc = Bun.spawn(
				[git, "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
				{ cwd: this.root, stderr: "ignore" },
			);
			const out = await new Response(proc.stdout).text();
			if ((await proc.exited) === 0) {
				this.git = true;
				paths = out.split("\0");
			}
		}
		paths ??= new Bun.Glob("**/*").scan({
			cwd: this.root,
			dot: true,
			onlyFiles: true,
			followSymlinks: false,
		});
		let count = 0;
		for await (const rel of paths) {
			if (this.closed) return;
			if (!rel || skip.test(rel)) continue;
			const file = path.resolve(this.root, rel);
			if (!this.allowed(file)) continue;
			if (final) {
				missing?.delete(file);
				this.change(file, true);
				if (++count % 128 === 0) await Bun.sleep(0);
				continue;
			}
			const st = fs.lstatSync(file, { throwIfNoEntry: false });
			if (!st || st.isDirectory()) continue;
			if (st.size > this.budget && st.size <= limit)
				this.files.set(file, {
					...absent,
					issue: "snapshot budget exceeded",
					hash: `${st.ino}:${st.size}:${st.ctimeMs}`,
				});
			else {
				const s = snapshot(file);
				this.files.set(file, s);
				if (s.text) this.budget -= st.size;
			}
			if (++count % 128 === 0) await Bun.sleep(0);
		}
		if (missing && !this.closed)
			for (const file of missing) this.change(file, true);
	}
	acknowledge(file: string, hash: unknown) {
		if (!this.allowed(file)) return;
		const current = snapshot(file);
		if (
			!current.issue &&
			(current.text === false
				? hash === false
				: createHash("sha256").update(current.text).digest("hex") === hash)
		)
			this.files.set(file, current);
	}
	change(file: string, uncertain: boolean) {
		if (file === this.reserved || !this.allowed(file) || this.ignored(file))
			return;
		const old = this.files.get(file) ?? absent;
		if (old.issue === "snapshot budget exceeded") {
			const st = fs.lstatSync(file, { throwIfNoEntry: false });
			if (st && old.hash === `${st.ino}:${st.size}:${st.ctimeMs}`) return;
		}
		const next = snapshot(file);
		const unsupported = old.issue || next.issue;
		if (
			old.text === next.text &&
			old.hash === next.hash &&
			old.issue === next.issue &&
			old.mode === next.mode
		)
			return;
		this.files.set(file, next);
		this.emit({
			type: "change",
			file,
			old: unsupported ? false : old.text,
			new: unsupported ? false : next.text,
			mode: old.mode,
			issue:
				old.issue ||
				next.issue ||
				(old.text === next.text
					? "metadata only"
					: uncertain
						? "unattributed write"
						: undefined),
		});
	}
	flush() {
		clearTimeout(this.timer);
		this.timer = undefined;
		if (!this.ready) return;
		for (const file of this.dirty) {
			if (!this.allowed(file)) continue;
			if (fs.lstatSync(file, { throwIfNoEntry: false })?.isDirectory())
				continue;
			if ([...this.calls.values()].some((set) => set.has(file))) continue;
			if (this.running) this.change(file, true);
		}
		this.dirty.clear();
	}
	begin(id: string, name: string, input: Record<string, unknown>) {
		if (["read", "grep", "glob", "find"].includes(name)) return;
		const files = new Set<string>();
		for (const raw of targets(name, input)) {
			const file = path.resolve(this.root, raw);
			if (!this.allowed(file) || this.ignored(file)) continue;
			if ([...this.calls.values()].some((set) => set.has(file)))
				this.ambiguous.add(file);
			else this.change(file, true);
			files.add(file);
		}
		if (!files.size) this.reconcile = true;
		for (const active of this.calls.values()) {
			if (!active.size || !files.size)
				for (const file of [...active, ...files]) this.ambiguous.add(file);
		}
		this.calls.set(id, files);
	}
	end(id: string, failed = false) {
		const files = this.calls.get(id);
		if (!files) return;
		this.calls.delete(id);
		for (const file of files) {
			if ([...this.calls.values()].some((set) => set.has(file))) continue;
			this.change(file, failed || this.ambiguous.delete(file));
		}
	}
	busy(file: string) {
		return (
			!this.ready ||
			[...this.calls.values()].some((set) => !set.size || set.has(file))
		);
	}
	async finish() {
		for (const id of this.calls.keys()) this.end(id, true);
		this.flush();
		if (this.reconcile) await this.inventory(true);
		this.close();
	}
	close() {
		this.closed = true;
		this.running = false;
		clearTimeout(this.timer);
		this.watch?.close();
		this.files.clear();
	}
}
