// Shared child-process ownership and per-operation deadline harness (Node).
// Kept identical between nativebit/scripts/proc_harness.mjs and
// taskdesk/scripts/proc_harness.mjs (verified by unit tests).

import { spawn as nodeSpawn, spawnSync as nodeSpawnSync } from "node:child_process";
import { performance } from "node:perf_hooks";

const IS_WIN = process.platform === "win32";
const IS_DARWIN = process.platform === "darwin";

export class HarnessTimeoutError extends Error {
  constructor(operation, timeoutMs, detail = "") {
    const base = `${operation} timed out after ${timeoutMs} ms`;
    super(detail ? `${base}\n${detail}` : base);
    this.name = "HarnessTimeoutError";
    this.operation = operation;
    this.timeoutMs = timeoutMs;
  }
}

export class HarnessFaultError extends Error {
  constructor(fault, context = "") {
    super(context ? `injected harness fault (${fault}): ${context}` : `injected harness fault (${fault})`);
    this.name = "HarnessFaultError";
    this.fault = fault;
  }
}

function parseFaultSpec() {
  const raw = process.env.NB_HARNESS_FAULT;
  if (!raw) return null;
  const sep = raw.indexOf(":");
  if (sep < 0) return { kind: raw, target: "" };
  return { kind: raw.slice(0, sep), target: raw.slice(sep + 1) };
}

function maybeInjectTimeout(operation, timeoutMs) {
  const fault = parseFaultSpec();
  if (!fault || fault.kind !== "timeout") return;
  if (!fault.target || operation.includes(fault.target)) {
    throw new HarnessTimeoutError(operation, timeoutMs, "injected timeout fault");
  }
}

export function signalProcessGroup(pid, sig) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  if (IS_WIN) {
    try {
      process.kill(pid, sig);
      return true;
    } catch (err) {
      if (err && err.code === "ESRCH") return false;
      throw err;
    }
  }
  try {
    process.kill(-pid, sig);
    return true;
  } catch (err) {
    if (err && err.code === "ESRCH") return false;
    // On macOS (XNU), kill(-pgid, sig) returns EPERM when every remaining
    // process in the group is already a zombie / exiting (it still succeeds
    // if any live descendant remains).
    if (err && err.code === "EPERM" && IS_DARWIN) return false;
    throw err;
  }
}

function killSyncWin(pid) {
  try {
    nodeSpawnSync("taskkill", ["/PID", String(pid), "/T", "/F"], { stdio: "ignore" });
  } catch {
    // Best-effort fallback.
  }
}

export function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export async function withTimeout(operation, timeoutMs, promiseOrFn, { redact } = {}) {
  maybeInjectTimeout(operation, timeoutMs);
  const clean = redact ?? ((s) => s);
  let timer;
  try {
    const pending = typeof promiseOrFn === "function" ? promiseOrFn() : promiseOrFn;
    return await Promise.race([
      pending,
      new Promise((_, reject) => {
        timer = setTimeout(() => {
          reject(new HarnessTimeoutError(clean(operation), timeoutMs));
        }, timeoutMs);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

export async function waitUntil(
  operation,
  timeoutMs,
  predicate,
  { intervalMs = 20, onTimeout, redact } = {},
) {
  maybeInjectTimeout(operation, timeoutMs);
  const clean = redact ?? ((s) => s);
  const deadline = performance.now() + timeoutMs;
  for (;;) {
    const value = await predicate();
    if (value) return value;
    if (performance.now() >= deadline) {
      const detail = onTimeout ? await onTimeout() : "";
      throw new HarnessTimeoutError(clean(operation), timeoutMs, detail ? clean(String(detail)) : "");
    }
    const remaining = deadline - performance.now();
    if (remaining <= 0) continue;
    await sleep(Math.min(intervalMs, remaining));
  }
}

const activeHarnesses = new Set();
let signalHandlersInstalled = false;

function emergencyKillAllSync() {
  for (const harness of activeHarnesses) {
    harness._killAllSync();
  }
}

function installProcessHandlers() {
  if (signalHandlersInstalled) return;
  signalHandlersInstalled = true;
  process.on("exit", () => {
    emergencyKillAllSync();
  });
  for (const [sig, code] of [
    ["SIGINT", 130],
    ["SIGTERM", 143],
  ]) {
    process.on(sig, () => {
      emergencyKillAllSync();
      process.exit(code);
    });
  }
}

class LineBuffer {
  constructor(stream, onChunk) {
    this.lines = [];
    this.waiters = [];
    this.closed = false;
    this.readIndex = 0;
    let pending = "";
    stream.setEncoding("utf8");
    stream.on("data", (chunk) => {
      if (onChunk) onChunk(chunk);
      pending += chunk;
      let at;
      while ((at = pending.indexOf("\n")) >= 0) {
        this.lines.push(pending.slice(0, at).replace(/\r$/, ""));
        pending = pending.slice(at + 1);
      }
      this._wake();
    });
    stream.on("end", () => {
      if (pending.length > 0) {
        this.lines.push(pending.replace(/\r$/, ""));
        pending = "";
      }
      this.closed = true;
      this._wake();
    });
  }

  _wake() {
    for (const waiter of this.waiters.splice(0)) waiter();
  }

  changed() {
    return new Promise((resolve) => this.waiters.push(resolve));
  }
}

export class ManagedProcess {
  constructor(harness, label, command, argv, options = {}) {
    const {
      cwd,
      env,
      stdio = ["ignore", "pipe", "pipe"],
      mark,
      redact,
    } = options;
    this.harness = harness;
    this.label = label;
    this.redact = redact ?? ((s) => String(s));
    this.out = "";
    this.err = "";
    this.markAt = undefined;
    this.started = performance.now();
    this.startError = undefined;
    this.closed = false;
    this.exited = false;
    this.exitCode = null;
    this.signalCode = null;
    this.timedOut = false;

    this.done = new Promise((resolveDone) => {
      this._resolveDone = (status) => {
        if (this.closed) return;
        this.closed = true;
        this.exited = true;
        this.exitCode = status.code;
        this.signalCode = status.signal;
        this.harness._untrack(this);
        resolveDone(status);
      };
    });

    this.process = nodeSpawn(command, argv, {
      cwd,
      env,
      stdio,
      detached: !IS_WIN,
    });
    this.pid = this.process.pid;

    // Never leak spawnargs (which may contain bearer tokens) in error messages.
    this.process.on("error", (err) => {
      this.startError = err?.code ?? this.redact(err?.message ?? "unknown spawn error");
      this._resolveDone({ code: null, signal: null });
    });

    if (this.process.stdout) {
      this.stdoutLines = new LineBuffer(this.process.stdout, (chunk) => {
        this.out += chunk;
        if (mark && this.markAt === undefined && mark.test(this.out)) {
          this.markAt = performance.now() - this.started;
        }
      });
    } else {
      this.stdoutLines = null;
    }

    if (this.process.stderr) {
      this.process.stderr.setEncoding("utf8");
      this.process.stderr.on("data", (chunk) => {
        this.err += chunk;
      });
    }

    this.process.on("exit", (code, signal) => {
      this.exited = true;
      this.exitCode = code;
      this.signalCode = signal;
    });
    this.process.on("close", (code, signal) => {
      this._resolveDone({ code, signal });
    });
  }

  get stdin() {
    return this.process.stdin;
  }

  get stdout() {
    return this.process.stdout;
  }

  get stderr() {
    return this.process.stderr;
  }

  tail(limit = 2000) {
    return this.redact(`--- stdout ---\n${this.out.slice(-limit)}\n--- stderr ---\n${this.err.slice(-limit)}`);
  }

  async waitForSpawn(operation, timeoutMs = 10_000) {
    maybeInjectTimeout(operation, timeoutMs);
    if (this.startError) {
      throw new Error(this.redact(`${this.label} failed to start (${this.startError})`));
    }
    if (this.pid !== undefined) return;
    await withTimeout(
      operation,
      timeoutMs,
      new Promise((resolve, reject) => {
        this.process.once("spawn", resolve);
        this.process.once("error", (err) => {
          reject(new Error(this.redact(`${this.label} failed to start (${err?.code ?? "unknown error"})`)));
        });
      }),
      { redact: this.redact },
    );
  }

  async waitForOutput(operation, regex, timeoutMs, { stream = "err" } = {}) {
    maybeInjectTimeout(operation, timeoutMs);
    return await waitUntil(
      operation,
      timeoutMs,
      () => {
        const text = stream === "out" ? this.out : this.err;
        const match = regex.exec(text);
        if (match) return match;
        if (this.startError) {
          throw new Error(this.redact(`${this.label} failed to start (${this.startError})`));
        }
        if (this.closed) {
          throw new Error(
            this.redact(`${this.label} exited (${this.signalCode ?? this.exitCode}) during ${operation}\n${this.tail()}`),
          );
        }
        return null;
      },
      { intervalMs: 10, onTimeout: () => this.tail(), redact: this.redact },
    );
  }

  async readLine(operation, timeoutMs) {
    maybeInjectTimeout(operation, timeoutMs);
    if (!this.stdoutLines) {
      throw new Error(`${this.label} has no piped stdout for ${operation}`);
    }
    const deadline = performance.now() + timeoutMs;
    for (;;) {
      if (this.stdoutLines.readIndex < this.stdoutLines.lines.length) {
        return this.stdoutLines.lines[this.stdoutLines.readIndex++];
      }
      if (this.startError) {
        throw new Error(this.redact(`${this.label} failed to start (${this.startError})`));
      }
      if (this.stdoutLines.closed) {
        return null;
      }
      const remaining = deadline - performance.now();
      if (remaining <= 0) {
        throw new HarnessTimeoutError(this.redact(operation), timeoutMs, this.tail());
      }
      await Promise.race([this.stdoutLines.changed(), sleep(Math.min(50, remaining))]);
    }
  }

  async waitForExit(operation, timeoutMs) {
    maybeInjectTimeout(operation, timeoutMs);
    let timer;
    let timedOut = false;
    try {
      const status = await Promise.race([
        this.done,
        new Promise((resolve) => {
          timer = setTimeout(() => {
            timedOut = true;
            this.timedOut = true;
            this.killSync("SIGKILL");
            resolve(null);
          }, timeoutMs);
        }),
      ]);
      if (timedOut) {
        if (this.pid !== undefined) await this.done;
        throw new HarnessTimeoutError(this.redact(operation), timeoutMs, this.tail());
      }
      if (this.startError) {
        throw new Error(this.redact(`${this.label} failed to start (${this.startError})`));
      }
      return status;
    } finally {
      clearTimeout(timer);
    }
  }

  killSync(sig = "SIGKILL") {
    if (this.pid === undefined) return;
    if (IS_WIN) {
      if (sig === "SIGKILL") {
        killSyncWin(this.pid);
      } else {
        signalProcessGroup(this.pid, sig);
      }
      return;
    }
    signalProcessGroup(this.pid, sig);
  }

  async kill(sig = "SIGKILL") {
    this.killSync(sig);
    if (this.pid !== undefined) {
      await this.done;
    }
    this.harness._untrack(this);
  }

  async terminate(graceMs = 3_000) {
    if (this.pid === undefined) {
      this.harness._untrack(this);
      return;
    }
    if (!this.exited) {
      this.killSync("SIGTERM");
    } else if (!IS_WIN) {
      // Leader may have exited while grandchildren remain in the process group.
      signalProcessGroup(this.pid, "SIGTERM");
    }
    const deadline = performance.now() + graceMs;
    while (performance.now() < deadline) {
      if (this.closed && (IS_WIN || !signalProcessGroup(this.pid, 0))) {
        this.harness._untrack(this);
        return;
      }
      const remaining = deadline - performance.now();
      if (remaining <= 0) break;
      await Promise.race([this.done, sleep(Math.min(25, remaining))]);
    }
    this.killSync("SIGKILL");
    await this.done;
    this.harness._untrack(this);
  }

  async reap(graceMs = 1_000) {
    await this.terminate(graceMs);
  }
}

export class ProcessHarness {
  constructor(name = "harness") {
    this.name = name;
    this.children = new Set();
    this.cleanups = [];
    this.spawnCount = 0;
    installProcessHandlers();
    activeHarnesses.add(this);
  }

  spawn(label, command, argv, options = {}) {
    const child = new ManagedProcess(this, label, command, argv, options);
    this.children.add(child);
    this.spawnCount += 1;

    const fault = parseFaultSpec();
    if (fault) {
      if (fault.kind === "fail_after_spawn" && (!fault.target || label.includes(fault.target))) {
        throw new HarnessFaultError(fault.kind, label);
      }
      if (fault.kind === "fail_after_n_spawns" && this.spawnCount === Number(fault.target)) {
        throw new HarnessFaultError(fault.kind, `spawn #${this.spawnCount} (${label})`);
      }
    }
    return child;
  }

  onCleanup(label, fn) {
    this.cleanups.push({ label, fn });
  }

  _untrack(child) {
    this.children.delete(child);
  }

  _killAllSync() {
    for (const child of [...this.children]) {
      try {
        child.killSync("SIGKILL");
      } catch {
        // Best-effort emergency shutdown.
      }
    }
  }

  async reapAll({ graceMs = 2_000 } = {}) {
    const errors = [];
    for (const { fn } of this.cleanups.splice(0).reverse()) {
      try {
        await fn();
      } catch (err) {
        errors.push(err);
      }
    }
    const pending = [...this.children];
    await Promise.all(
      pending.map(async (child) => {
        try {
          await child.terminate(graceMs);
        } catch (err) {
          errors.push(err);
        }
      }),
    );
    activeHarnesses.delete(this);
    if (errors.length === 1) throw errors[0];
    if (errors.length > 1) throw new AggregateError(errors, `${this.name}: cleanup errors`);
  }
}

export async function withHarness(name, fn) {
  if (typeof name === "function") {
    fn = name;
    name = "harness";
  }
  const harness = new ProcessHarness(name);
  let primaryError;
  let result;
  try {
    result = await fn(harness);
  } catch (err) {
    primaryError = err;
  }
  try {
    await harness.reapAll();
  } catch (cleanupErr) {
    if (!primaryError) throw cleanupErr;
  }
  if (primaryError) throw primaryError;
  return result;
}
