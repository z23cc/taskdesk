// Child-process ownership and deadlines for verification scripts (Node, POSIX only).
//
// Byte-identical copies live in nativebit/scripts and taskdesk/scripts; proc_harness.py is the
// Python twin with the same structure and names. The module keeps these invariants:
//
// 1. Ownership is per process group. Every child starts its own group and is registered in the
//    same tick as `spawn`, so no signal can arrive between the two. A child is released only once
//    its group has no live member (zombies awaiting their parent do not count), never merely
//    because the leader exited. Once `reapAll` starts, the harness refuses new children and
//    cleanups, so work that outlived its deadline cannot start unowned processes.
// 2. Every wait takes a budget in milliseconds or a shared `Deadline`, uses only the time left on
//    it, checks it before reporting success and never extends it. `withTimeout` takes a function,
//    so the work starts inside the budget.
// 3. Cleanup is bounded: SIGTERM to each group, a grace period of real sleeps, SIGKILL, a bounded
//    wait for the output pipes to close, then the pipes are destroyed and the failure is thrown.
// 4. SIGINT, SIGTERM and SIGHUP kill every owned group and exit with 128 + signal number, even
//    when the script listens for the signal too; the `exit` event kills whatever is still owned.
// 5. Lines are bytes up to a newline. Bytes left without a newline at EOF are not a line; read
//    them with `stdoutRemainder()`. `readLine` decodes strictly unless told otherwise.
// 6. EPERM from kill(-pgid) means "group empty" only when listing the group finds no live member;
//    otherwise it is thrown as `HarnessSignalError`. A listing that cannot read a process (other
//    than one that is gone) is an error, and one group failing to probe never stops the others.
// 7. POSIX only: importing on Windows fails.
// 8. Fault injection (NB_HARNESS_FAULT) is off unless the variable is set; whatever a callback
//    throws, including null, is rethrown.
// 9. Piped stdout/stderr are always drained, so a child never blocks on a full pipe nobody reads;
//    `stdoutLimit`/`stderrLimit` keep only the tail of the text captures.

import { spawn as nodeSpawn, spawnSync } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
import { constants as osConstants } from "node:os";
import { performance } from "node:perf_hooks";
import { StringDecoder } from "node:string_decoder";

if (process.platform === "win32") {
  throw new Error("proc_harness supports POSIX hosts only (macOS and Linux)");
}

export const GRACE_MS = 2_000;
export const KILL_WAIT_MS = 2_000;
export const PIPE_WAIT_MS = 1_000;
export const POLL_MS = 20;
// `onTimeout` runs after the deadline has passed, so it gets its own small fixed cap.
export const DIAGNOSTIC_MS = 1_000;
const TERMINATING_SIGNALS = ["SIGINT", "SIGTERM", "SIGHUP"];

export class HarnessTimeoutError extends Error {
  constructor(operation, timeoutMs, detail = "") {
    const base = `${operation} timed out after ${timeoutMs} ms`;
    super(detail ? `${base}\n${detail}` : base);
    this.name = "HarnessTimeoutError";
    this.operation = operation;
    this.timeoutMs = timeoutMs;
    this.detail = detail;
  }
}

export class HarnessSignalError extends Error {
  constructor(message) {
    super(message);
    this.name = "HarnessSignalError";
  }
}

export class HarnessCleanupError extends Error {
  constructor(problems) {
    super(`cleanup failed:\n${problems.map((p) => `  - ${p}`).join("\n")}`);
    this.name = "HarnessCleanupError";
    this.problems = problems;
  }
}

export class HarnessFaultError extends Error {
  constructor(fault, context) {
    super(`injected harness fault (${fault}): ${context}`);
    this.name = "HarnessFaultError";
    this.fault = fault;
  }
}

function parseFault(raw) {
  if (!raw) return null;
  const at = raw.indexOf(":");
  return at < 0 ? [raw, ""] : [raw.slice(0, at), raw.slice(at + 1)];
}

const FAULT = parseFault(process.env.NB_HARNESS_FAULT);

export class Deadline {
  constructor(operation, timeoutMs) {
    if (!(timeoutMs >= 0)) throw new RangeError(`${operation}: timeout must be >= 0, got ${timeoutMs}`);
    this.operation = operation;
    this.timeoutMs = timeoutMs;
    this._end = performance.now() + timeoutMs;
    this._signal = undefined;
    if (FAULT !== null && FAULT[0] === "timeout" && operation.includes(FAULT[1])) {
      throw new HarnessTimeoutError(operation, timeoutMs, "injected timeout fault");
    }
  }

  static of(operation, budget) {
    return budget instanceof Deadline ? budget : new Deadline(operation, budget);
  }

  remaining() {
    return Math.max(0, this._end - performance.now());
  }

  expired() {
    return performance.now() >= this._end;
  }

  /** An AbortSignal that aborts with a TimeoutError when the deadline passes. */
  get signal() {
    this._signal ??= AbortSignal.timeout(Math.ceil(this.remaining()));
    return this._signal;
  }

  error(operation = this.operation, detail = "") {
    return new HarnessTimeoutError(operation, this.timeoutMs, detail);
  }

  check(detail = "", operation = this.operation) {
    if (this.expired()) throw this.error(operation, detail);
  }
}

export function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

const TIMED_OUT = Symbol("timed out");

/** Settles like `promise`, or with TIMED_OUT after `ms`; a late rejection is absorbed. */
async function raceTimer(promise, ms) {
  promise.catch(() => {});
  let timer;
  try {
    return await Promise.race([promise, new Promise((resolve) => (timer = setTimeout(resolve, ms, TIMED_OUT)))]);
  } finally {
    clearTimeout(timer);
  }
}

/** Run `start(deadline)` and settle with its result, or throw once the deadline passes. */
export async function withTimeout(operation, budget, start, { redact = (s) => s } = {}) {
  if (typeof start !== "function") {
    throw new TypeError(`withTimeout(${operation}) needs a function that starts the work`);
  }
  const deadline = Deadline.of(operation, budget);
  deadline.check("", redact(operation));
  const value = await raceTimer(Promise.resolve().then(() => start(deadline)), deadline.remaining());
  if (value === TIMED_OUT || deadline.expired()) throw deadline.error(redact(operation));
  return value;
}

/**
 * Call `predicate(deadline)` until it returns a truthy value before the deadline. An async
 * predicate is raced against the time left; a truthy value that arrives late is still a timeout.
 * `onTimeout` supplies diagnostics and is capped at DIAGNOSTIC_MS.
 */
export async function waitUntil(
  operation,
  budget,
  predicate,
  { intervalMs = POLL_MS, onTimeout, redact = (s) => s } = {},
) {
  const deadline = Deadline.of(operation, budget);
  for (;;) {
    let value = TIMED_OUT;
    if (!deadline.expired()) {
      value = await raceTimer(Promise.resolve().then(() => predicate(deadline)), deadline.remaining());
    }
    if (value === TIMED_OUT || deadline.expired()) {
      throw deadline.error(redact(operation), redact(await diagnose(onTimeout)));
    }
    if (value) return value;
    await sleep(Math.min(intervalMs, deadline.remaining()));
  }
}

async function diagnose(onTimeout) {
  if (!onTimeout) return "";
  try {
    const detail = await raceTimer(Promise.resolve().then(onTimeout), DIAGNOSTIC_MS);
    return detail === TIMED_OUT ? `[diagnostics timed out after ${DIAGNOSTIC_MS} ms]` : String(detail ?? "");
  } catch (error) {
    return `[diagnostics failed: ${error?.message ?? error}]`;
  }
}

// -- process groups -----------------------------------------------------------------------------

/** PIDs in process group `pgid` that are not zombies; throws if the group cannot be read. */
function liveMembers(pgid) {
  const live = [];
  if (process.platform === "linux") {
    for (const entry of readdirSync("/proc")) {
      if (!/^\d+$/.test(entry)) continue;
      let stat;
      try {
        stat = readFileSync(`/proc/${entry}/stat`, "latin1");
      } catch (error) {
        // Only a process that is gone may be skipped; anything else could hide a live member.
        if (error.code === "ENOENT" || error.code === "ESRCH") continue;
        throw new HarnessSignalError(`cannot list process group ${pgid}: /proc/${entry}/stat: ${error.code ?? error.message}`);
      }
      // The command name may contain spaces and parentheses; fields resume after the last ')'.
      const fields = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
      if (Number(fields[2]) === pgid && fields[0] !== "Z" && fields[0] !== "X") live.push(Number(entry));
    }
    return live;
  }
  const listing = spawnSync("ps", ["-A", "-o", "pid=,pgid=,stat="], { encoding: "utf8", timeout: 5_000 });
  if (listing.error || listing.status !== 0) {
    throw new HarnessSignalError(`cannot list process group ${pgid}: ${listing.error?.message ?? listing.stderr}`);
  }
  for (const row of listing.stdout.split("\n")) {
    const parts = row.trim().split(/\s+/);
    if (parts.length >= 3 && Number(parts[1]) === pgid && !parts[2].startsWith("Z")) live.push(Number(parts[0]));
  }
  return live;
}

/** True while process group `pgid` has a member that is not a zombie. */
export function groupAlive(pgid) {
  try {
    process.kill(-pgid, 0);
  } catch (error) {
    if (error.code === "ESRCH") return false;
    if (error.code === "EPERM") return liveMembers(pgid).length > 0;
    throw error;
  }
  // XNU's killpg1 skips zombies, so success means a live member answered.
  return process.platform === "darwin" ? true : liveMembers(pgid).length > 0;
}

/**
 * Send `sig` to group `pgid`. False if the group has no live member left.
 *
 * XNU answers EPERM for a group that holds only zombies; a sandbox that denies signals also
 * answers EPERM while members are alive. Listing the group tells the two apart.
 */
export function signalProcessGroup(pgid, sig) {
  if (!Number.isInteger(pgid) || pgid <= 0) throw new RangeError(`invalid process group ${pgid}`);
  try {
    process.kill(-pgid, sig);
    return true;
  } catch (error) {
    if (error.code === "ESRCH") return false;
    if (error.code !== "EPERM") throw error;
    let live;
    try {
      live = liveMembers(pgid);
    } catch (listing) {
      throw new HarnessSignalError(`cannot signal process group ${pgid} (EPERM) and ${listing.message}`);
    }
    if (live.length) {
      throw new HarnessSignalError(`cannot signal process group ${pgid} (EPERM; live members ${live.join(", ")})`);
    }
    return false;
  }
}

// -- signals and process exit -------------------------------------------------------------------

const harnesses = new Set();
let handlersInstalled = false;

function killOwnedGroups() {
  for (const harness of harnesses) {
    for (const child of harness.children) {
      if (child.gone || child.pgid === undefined) continue;
      try {
        process.kill(-child.pgid, "SIGKILL");
      } catch {
        // Best effort while the process is going down.
      }
    }
  }
}

// Exits even when the script has its own listener: the owned groups are already dead, so carrying
// on would only report results from killed children.
function onSignal(sig) {
  killOwnedGroups();
  process.exit(128 + osConstants.signals[sig]);
}

function installHandlers() {
  if (handlersInstalled) return;
  handlersInstalled = true;
  process.on("exit", killOwnedGroups);
  for (const sig of TERMINATING_SIGNALS) process.on(sig, onSignal);
}

// -- owned processes ------------------------------------------------------------------------------

/** Text capture of one stream, keeping at most `limit` trailing characters. */
class Capture {
  constructor(limit) {
    this.limit = limit;
    this.text = "";
    this.decoder = new StringDecoder("utf8");
    this.eof = true;
  }

  append(chunk) {
    this.text += this.decoder.write(chunk);
    if (this.text.length > this.limit) this.text = this.limit > 0 ? this.text.slice(-this.limit) : "";
  }
}

const strictUtf8 = new TextDecoder("utf-8", { fatal: true });

export class ManagedProcess {
  constructor(harness, label, command, argv, options = {}) {
    const {
      cwd,
      env,
      stdio = ["ignore", "pipe", "pipe"],
      mark,
      redact = (s) => String(s),
      stdoutLimit = Infinity,
      stderrLimit = Infinity,
    } = options;
    this.harness = harness;
    this.label = label;
    this.redact = redact;
    this.mark = mark;
    this.markAt = undefined;
    this.gone = false;
    this.spawned = false;
    this.startError = undefined;
    this.exited = false;
    this.exitCode = null;
    this.signalCode = null;
    this._lines = [];
    this._partial = Buffer.alloc(0);
    this._out = new Capture(stdoutLimit);
    this._err = new Capture(stderrLimit);
    this._waiters = new Set();
    this.started = performance.now();

    this.process = nodeSpawn(command, argv, { cwd, env, stdio, detached: true });
    this.pid = this.pgid = this.process.pid;
    harness._register(this);

    // The error object carries spawnargs, which may hold a token: keep only its code.
    this.process.on("error", (error) => {
      this.startError ??= error?.code ?? "unknown error";
      this._wake();
    });
    this.process.on("spawn", () => {
      this.spawned = true;
      this._wake();
    });
    this.process.on("exit", (code, signal) => {
      this.exited = true;
      this.exitCode = code;
      this.signalCode = signal;
      this._wake();
    });
    this.process.stdin?.on("error", () => {});
    this._attach(this.process.stdout, this._out, true);
    this._attach(this.process.stderr, this._err, false);
  }

  _attach(stream, capture, lines) {
    if (!stream) return;
    capture.eof = false;
    stream.on("data", (chunk) => {
      capture.append(chunk);
      if (lines) {
        this._splitLines(chunk);
        if (this.mark && this.markAt === undefined && this.mark.test(capture.text)) {
          this.markAt = performance.now() - this.started;
        }
      }
      this._wake();
    });
    stream.on("error", () => {});
    stream.on("close", () => {
      capture.eof = true;
      this._wake();
    });
  }

  _splitLines(chunk) {
    let buffer = this._partial.length ? Buffer.concat([this._partial, chunk]) : chunk;
    let at;
    while ((at = buffer.indexOf(0x0a)) >= 0) {
      const end = at > 0 && buffer[at - 1] === 0x0d ? at - 1 : at;
      this._lines.push(Buffer.from(buffer.subarray(0, end)));
      buffer = buffer.subarray(at + 1);
    }
    this._partial = Buffer.from(buffer);
  }

  _wake() {
    for (const wake of this._waiters) wake();
    this._waiters.clear();
  }

  /** Resolves on the next stream, exit or spawn event, or after `ms`. */
  async _changed(ms) {
    let wake;
    const changed = new Promise((resolve) => (wake = resolve));
    this._waiters.add(wake);
    try {
      await raceTimer(changed, ms);
    } finally {
      this._waiters.delete(wake);
    }
  }

  get stdin() {
    return this.process.stdin;
  }

  get out() {
    return this._out.text;
  }

  get err() {
    return this._err.text;
  }

  tail(limit = 2000) {
    return this.redact(
      `--- ${this.label} stdout ---\n${this.out.slice(-limit)}\n--- ${this.label} stderr ---\n${this.err.slice(-limit)}`,
    );
  }

  _startFailure(operation) {
    return new Error(this.redact(`${this.label} failed to start (${this.startError}) during ${operation}`));
  }

  _timeout(deadline, operation, detail = this.tail()) {
    return deadline.error(this.redact(operation), detail);
  }

  // -- waits --------------------------------------------------------------------------------------

  async waitForSpawn(operation, budget) {
    const deadline = Deadline.of(operation, budget);
    for (;;) {
      if (deadline.expired()) throw this._timeout(deadline, operation);
      if (this.startError) throw this._startFailure(operation);
      if (this.spawned) return;
      await this._changed(deadline.remaining());
    }
  }

  /** The next newline-terminated stdout line as a Buffer without its newline; null at EOF. */
  async readLineBytes(operation, budget) {
    const deadline = Deadline.of(operation, budget);
    if (!this.process.stdout) throw new Error(`${this.label} has no piped stdout for ${operation}`);
    for (;;) {
      if (deadline.expired()) throw this._timeout(deadline, operation);
      if (this._lines.length) return this._lines.shift();
      if (this.startError) throw this._startFailure(operation);
      if (this._out.eof) return null;
      await this._changed(deadline.remaining());
    }
  }

  /** The next stdout line decoded as UTF-8: `errors: "strict"` throws on bad bytes, "replace" substitutes. */
  async readLine(operation, budget, { errors = "strict" } = {}) {
    const raw = await this.readLineBytes(operation, budget);
    if (raw === null) return null;
    return errors === "strict" ? strictUtf8.decode(raw) : raw.toString("utf8");
  }

  /** Bytes after the last newline once stdout reached EOF; null while it is still open. */
  stdoutRemainder() {
    return this._out.eof ? Buffer.from(this._partial) : null;
  }

  /** Wait until the captured text of `stream` ("out" or "err") matches `regex`. */
  async waitForOutput(operation, regex, budget, { stream = "err" } = {}) {
    const deadline = Deadline.of(operation, budget);
    const capture = stream === "out" ? this._out : this._err;
    for (;;) {
      if (deadline.expired()) throw this._timeout(deadline, operation);
      const match = regex.exec(capture.text);
      if (match) return match;
      if (this.startError) throw this._startFailure(operation);
      if (capture.eof && this.exited) {
        throw new Error(
          this.redact(`${this.label} exited (${this.signalCode ?? this.exitCode}) during ${operation}\n${this.tail()}`),
        );
      }
      await this._changed(deadline.remaining());
    }
  }

  /** Wait for the leader to exit and its piped output to reach EOF; SIGKILL on timeout. */
  async waitForExit(operation, budget) {
    const deadline = Deadline.of(operation, budget);
    for (;;) {
      if (this.startError) throw this._startFailure(operation);
      if (deadline.expired()) {
        this._killQuietly();
        let detail = this.tail();
        if (this.exited) {
          detail = `${this.label} exited (${this.signalCode ?? this.exitCode}) but another process still holds its output pipes open\n${detail}`;
        }
        throw this._timeout(deadline, operation, detail);
      }
      if (this.exited && this._out.eof && this._err.eof) return { code: this.exitCode, signal: this.signalCode };
      await this._changed(deadline.remaining());
    }
  }

  // -- signals and cleanup ------------------------------------------------------------------------

  /** Send `sig` to the whole group; false once the group has no live member. */
  sendSignal(sig) {
    if (this.gone || this.pgid === undefined) return false;
    return signalProcessGroup(this.pgid, sig);
  }

  /** Send `sig` to the group and wait (bounded) for the leader to exit. */
  async kill(sig = "SIGKILL", timeoutMs = KILL_WAIT_MS) {
    this.sendSignal(sig);
    const end = performance.now() + timeoutMs;
    while (!this.exited && this.pgid !== undefined) {
      const remaining = end - performance.now();
      if (remaining <= 0) {
        throw new HarnessCleanupError([`${this.label} (pid ${this.pid}) did not exit within ${timeoutMs} ms of ${sig}`]);
      }
      await this._changed(remaining);
    }
    return { code: this.exitCode, signal: this.signalCode };
  }

  /** SIGTERM, grace, SIGKILL and pipe shutdown for this child alone; throws on failure. */
  async terminate(graceMs = GRACE_MS) {
    await this.harness._stop([this], graceMs);
  }

  async reap(graceMs = GRACE_MS) {
    await this.terminate(graceMs);
  }

  _killQuietly() {
    try {
      this.sendSignal("SIGKILL");
    } catch {
      // Reported by cleanup, which retries and lists the group.
    }
  }

  _checkGone() {
    if (!this.gone && (this.pgid === undefined || (this.exited && !groupAlive(this.pgid)))) this.gone = true;
    return this.gone;
  }

  /** Wait for EOF on the output pipes until `end`, then destroy them. */
  async _closeIo(end) {
    let problem;
    while (!(this._out.eof && this._err.eof)) {
      const remaining = end - performance.now();
      if (remaining <= 0) {
        problem =
          `${this.label} (pid ${this.pid}): its output pipes stayed open after the group exited ` +
          `(held by a process outside the group); destroyed them`;
        break;
      }
      await this._changed(remaining);
    }
    for (const stream of [this.process.stdin, this.process.stdout, this.process.stderr]) stream?.destroy();
    return problem;
  }
}

export class ProcessHarness {
  constructor(name = "harness") {
    this.name = name;
    this.children = new Set();
    this.cleanups = [];
    this.spawnCount = 0;
    this.closed = false;
    installHandlers();
    harnesses.add(this);
  }

  _register(child) {
    this.children.add(child);
  }

  /** Throws once cleanup has started: work that outlived its deadline must not start processes. */
  _checkOpen(what) {
    if (this.closed) throw new Error(`${this.name}: ${what} after cleanup started`);
  }

  spawn(label, command, argv, options = {}) {
    this._checkOpen(`spawn of ${label}`);
    const child = new ManagedProcess(this, label, command, argv, options);
    this.spawnCount += 1;
    if (FAULT !== null) {
      const [kind, target] = FAULT;
      if (kind === "fail_after_spawn" && label.includes(target)) throw new HarnessFaultError(kind, label);
      if (kind === "fail_after_n_spawns" && String(this.spawnCount) === target) {
        throw new HarnessFaultError(kind, `spawn #${this.spawnCount} (${label})`);
      }
    }
    return child;
  }

  /** Run `fn` before the children are stopped, bounded by `timeoutMs`. */
  onCleanup(label, fn, { timeoutMs = 10_000 } = {}) {
    this._checkOpen(`onCleanup(${label})`);
    this.cleanups.push({ label, fn, timeoutMs });
  }

  async _stop(children, graceMs) {
    const problems = [];
    const refused = new Map();
    // A group that cannot be probed stays live and is reported; it never stops the others.
    const gone = (child) => {
      try {
        return child._checkGone();
      } catch (error) {
        refused.set(child, error.message);
        return false;
      }
    };
    let live = children.filter((child) => !gone(child));
    for (const [sig, waitMs] of [["SIGTERM", graceMs], ["SIGKILL", KILL_WAIT_MS]]) {
      for (const child of live) {
        try {
          child.sendSignal(sig);
        } catch (error) {
          refused.set(child, error.message);
        }
      }
      const end = performance.now() + waitMs;
      while (live.length) {
        live = live.filter((child) => !gone(child));
        const remaining = end - performance.now();
        if (!live.length || remaining <= 0) break;
        await sleep(Math.min(POLL_MS, remaining));
      }
    }
    for (const child of live) {
      problems.push(refused.get(child) ?? `${child.label} (group ${child.pgid}) still has live members after SIGKILL`);
    }
    const pipesEnd = performance.now() + PIPE_WAIT_MS;
    for (const problem of await Promise.all(children.map((child) => child._closeIo(pipesEnd)))) {
      if (problem) problems.push(problem);
    }
    for (const child of children) if (child.gone) this.children.delete(child);
    if (problems.length) throw new HarnessCleanupError(problems);
  }

  async reapAll({ graceMs = GRACE_MS } = {}) {
    this.closed = true;
    const problems = [];
    for (const { label, fn, timeoutMs } of this.cleanups.splice(0).reverse()) {
      try {
        await withTimeout(`cleanup ${label}`, timeoutMs, fn);
      } catch (error) {
        problems.push(`cleanup ${label}: ${error?.message ?? error}`);
      }
    }
    try {
      await this._stop([...this.children], graceMs);
    } catch (error) {
      if (!(error instanceof HarnessCleanupError)) throw error;
      problems.push(...error.problems);
    }
    if (!this.children.size) harnesses.delete(this);
    if (problems.length) throw new HarnessCleanupError(problems);
  }
}

/** Attach a cleanup failure to the error that is already propagating. */
function noteCleanupFailure(primary, cleanup) {
  if (!(primary instanceof Error)) return cleanup;
  const note = `\n[${cleanup.message}]`;
  primary.cleanupError = cleanup;
  primary.message += note;
  if (typeof primary.stack === "string") primary.stack += note;
  return primary;
}

/** Run `fn(harness)` and reap everything it spawned, whatever happens. */
export async function withHarness(name, fn) {
  if (typeof name === "function") [name, fn] = ["harness", name];
  const harness = new ProcessHarness(name);
  let failed = false;
  let failure;
  let result;
  try {
    result = await fn(harness);
  } catch (error) {
    failed = true;
    failure = error;
  }
  try {
    await harness.reapAll();
  } catch (cleanup) {
    if (!failed) throw cleanup;
    throw noteCleanupFailure(failure, cleanup);
  }
  if (failed) throw failure;
  return result;
}
