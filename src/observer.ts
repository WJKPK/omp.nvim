import { createHash } from "node:crypto";
import * as fs from "node:fs";
import * as path from "node:path";

const skip =
	/(^|\/)(\.git|\.hg|\.svn|node_modules|target|dist|build|\.venv|__pycache__|\.cache|\.direnv|vendor)(\/|$)/;
const limit = 512 * 1024;
const writeTtl = 30_000;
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
	writes = new Map<
		number,
		{ file: string; before: string | false; timer: Timer }
	>();
	writeFiles = new Map<string, number>();
	watches = new Map<string, fs.FSWatcher>();
	watchWarned = false;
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
	allowedDir(dir: string) {
		const rel = path.relative(this.root, dir);
		if (
			rel.startsWith("../") ||
			rel === ".." ||
			rel.includes("\n") ||
			skip.test(rel)
		)
			return false;
		try {
			return fs.realpathSync(dir) === dir;
		} catch {
			return false;
		}
	}
	watchDir(dir: string) {
		if (this.closed || this.watches.has(dir) || !this.allowedDir(dir))
			return false;
		let watcher: fs.FSWatcher;
		try {
			watcher = fs.watch(dir, (_, name) => this.onWatch(dir, name));
		} catch {
			return false;
		}
		this.watches.set(dir, watcher);
		watcher.on("error", () => {
			if (this.watches.get(dir) === watcher) this.watches.delete(dir);
			try {
				watcher.close();
			} catch {}
			if (!this.closed && !this.watchWarned) {
				this.watchWarned = true;
				this.emit({
					type: "warning",
					message: "Workspace watcher failed; only tool snapshots reliable",
				});
			}
		});
		return true;
	}
	onWatch(dir: string, name: string | Buffer | null) {
		if (this.closed || !name) return;
		const entry = typeof name === "string" ? name : name.toString();
		const file = path.resolve(dir, entry);
		const rel = path.relative(this.root, file);
		if (
			!rel ||
			rel === ".." ||
			rel.startsWith("../") ||
			rel.includes("\n") ||
			skip.test(rel)
		)
			return;
		const st = fs.lstatSync(file, { throwIfNoEntry: false });
		if (st?.isDirectory()) {
			void this.watchTree(file);
			return;
		}
		if (!st) this.unwatchTree(file);
		this.dirty.add(file);
		if (!this.timer) this.timer = setTimeout(() => this.flush(), 100);
	}
	async watchTree(dir: string) {
		if (this.closed || !this.allowedDir(dir) || !this.watchDir(dir)) return;
		let entries: fs.Dirent[];
		try {
			entries = await fs.promises.readdir(dir, { withFileTypes: true });
		} catch {
			return;
		}
		if (this.closed) return;
		for (const entry of entries) {
			const file = path.join(dir, entry.name);
			const rel = path.relative(this.root, file);
			if (skip.test(rel)) continue;
			if (entry.isDirectory()) await this.watchTree(file);
			else if (entry.isFile()) this.dirty.add(file);
		}
		if (this.dirty.size && !this.timer)
			this.timer = setTimeout(() => this.flush(), 100);
	}
	unwatchTree(dir: string) {
		for (const [watched, watcher] of this.watches) {
			if (watched !== dir && !watched.startsWith(dir + path.sep)) continue;
			this.watches.delete(watched);
			try {
				watcher.close();
			} catch {}
		}
	}
	async start() {
		this.running = true;
		if (!this.watchDir(this.root))
			this.emit({
				type: "warning",
				message: "No recursive filesystem watcher",
			});
		await this.inventory(false);
		this.ready = true;
		if (this.dirty.size && !this.timer)
			this.timer = setTimeout(() => this.flush(), 0);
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
			if (!final) this.watchDir(path.dirname(file));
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
	writeStarted(operation: number, file: string, before: string | false) {
		if (
			this.closed ||
			file === this.reserved ||
			!this.allowed(file) ||
			this.ignored(file) ||
			this.writes.has(operation)
		)
			return;
		const active = this.writeFiles.get(file);
		if (active !== undefined) this.ambiguous.add(file);
		if ([...this.calls.values()].some((set) => !set.size || set.has(file)))
			this.ambiguous.add(file);
		const timer = setTimeout(() => this.expireWrite(operation), writeTtl);
		this.writes.set(operation, { file, before, timer });
		this.writeFiles.set(file, (active ?? 0) + 1);
	}
	expireWrite(operation: number) {
		const started = this.writes.get(operation);
		if (!started) return;
		this.writes.delete(operation);
		clearTimeout(started.timer);
		const count = this.writeFiles.get(started.file) ?? 0;
		if (count <= 1) this.writeFiles.delete(started.file);
		else this.writeFiles.set(started.file, count - 1);
		if (this.closed) return;
		if (!this.ready && !this.files.has(started.file)) return;
		this.ambiguous.add(started.file);
		if (this.writeFiles.has(started.file)) return;
		const concurrent = [...this.calls.values()].some(
			(set) => !set.size || set.has(started.file),
		);
		if (concurrent) return;
		this.ambiguous.delete(started.file);
		this.change(started.file, true);
	}
	writeFinished(
		operation: number,
		file: string,
		before: string | false,
		after: string | false | undefined,
	) {
		const started = this.writes.get(operation);
		if (!started || started.file !== file) return;
		clearTimeout(started.timer);
		this.writes.delete(operation);
		const count = this.writeFiles.get(file) ?? 0;
		if (count <= 1) this.writeFiles.delete(file);
		else this.writeFiles.set(file, count - 1);
		if (
			this.closed ||
			file === this.reserved ||
			!this.allowed(file) ||
			this.ignored(file)
		)
			return;
		if (this.writeFiles.has(file)) {
			this.ambiguous.add(file);
			return;
		}
		const known = this.files.has(file);
		const old = this.files.get(file) ?? absent;
		const current = snapshot(file);
		const currentRevision = current.issue
			? undefined
			: current.text === false
				? false
				: createHash("sha256").update(current.text).digest("hex");
		const concurrent = [...this.calls.values()].some(
			(set) => !set.size || set.has(file),
		);
		if (
			!this.ready &&
			!known &&
			!this.ambiguous.has(file) &&
			!concurrent &&
			started.before === before &&
			after !== undefined &&
			after === currentRevision &&
			!current.issue
		) {
			this.files.set(file, current);
			this.dirty.delete(file);
			return;
		}
		const verified =
			!this.ambiguous.has(file) &&
			!concurrent &&
			started.before === before &&
			!old.issue &&
			started.before ===
				(old.text === false
					? false
					: createHash("sha256").update(old.text).digest("hex")) &&
			after !== undefined &&
			after === currentRevision;
		if (verified) this.files.set(file, current);
		this.dirty.delete(file);
		if (verified) {
			this.ambiguous.delete(file);
			if (old.text !== current.text || old.mode !== current.mode) {
				this.emit({
					type: "change",
					file,
					old: old.text,
					new: current.text,
					mode: old.mode,
					origin: "user",
				});
			}
			return;
		}
		if (concurrent) {
			this.ambiguous.add(file);
			return;
		}
		this.ambiguous.delete(file);
		this.change(file, true);
	}
	change(file: string, uncertain: boolean) {
		if (
			file === this.reserved ||
			this.writeFiles.has(file) ||
			!this.allowed(file) ||
			this.ignored(file)
		)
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
		if (!files.size)
			for (const file of this.writeFiles.keys()) this.ambiguous.add(file);
		else
			for (const file of files)
				if (this.writeFiles.has(file)) this.ambiguous.add(file);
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
			this.change(
				file,
				failed ||
					(this.writeFiles.has(file)
						? this.ambiguous.has(file)
						: this.ambiguous.delete(file)),
			);
		}
	}
	busy(file: string) {
		return (
			!this.ready ||
			this.writeFiles.has(file) ||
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
		for (const watcher of this.watches.values()) {
			try {
				watcher.close();
			} catch {}
		}
		this.watches.clear();
		for (const { timer } of this.writes.values()) clearTimeout(timer);
		this.writes.clear();
		this.writeFiles.clear();
		this.files.clear();
	}
}
