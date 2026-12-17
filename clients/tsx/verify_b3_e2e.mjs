#!/usr/bin/env node
// Wave B3 end-to-end check: one TaskDeskSlice.tsx bundle, run by the macOS
// host and by the Web host against a real `taskdesk/server`, through the five
// live scenarios.
//
//   node clients/tsx/verify_b3_e2e.mjs [--skip-build] [--only mac|web] [--browser chrome|webkit|all]
//
// Set PLAYWRIGHT_MODULE to the Playwright entry point and install its WebKit
// build before running the default (both browsers).
//
// Each platform gets its own temporary SQLite database, a real HTTP server, the
// drop proxy in front of it, and an independent `server --stdio` process as the
// external MCP agent. Nothing here talks to the network beyond 127.0.0.1.

import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, realpathSync, rmSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { DatabaseSync } from "node:sqlite";
import { Deadline, withHarness, withTimeout } from "../../scripts/proc_harness.mjs";

const TSX = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(TSX, "../..");
const SERVER_BIN = join(ROOT, "_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe");
// The shipped artifacts, as build_release.sh leaves them.
const MAC_BIN = join(TSX, "_build/release/taskdesk_tsx.exe");
const WEB_WASM = join(TSX, "_build/release/taskdesk_tsx.wasm");
const BUNDLE = join(TSX, "dist/app.bundle.js");
const PROXY = join(ROOT, "scripts/drop_proxy.py");
const TOKEN = "human-alice";
const PROTOCOL_VERSION = "2025-11-25";
const BOOT_MS = 20_000;
const MARKER_MS = 180_000;
const SSE_BUDGET_MS = 1_000;

const args = process.argv.slice(2);
const flag = (name) => args.includes(name);
const option = (name) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : undefined;
};
const only = option("--only");
const browser = flag("--browser") ? option("--browser") : "all";

function assert(condition, message) {
  if (!condition) throw new Error(typeof message === "function" ? message() : message);
}

function run(command, argv, cwd) {
  const result = spawnSync(command, argv, { cwd, stdio: "inherit" });
  assert(result.status === 0, `${command} ${argv.join(" ")} exited with ${result.status}`);
}

function build() {
  run("bash", [join(TSX, "build_release.sh")], ROOT);
  run("moon", ["build", "--deny-warn", "--target", "native", "./cmd/main"], join(ROOT, "server"));
}

// -- processes -----------------------------------------------------------------

class Http {
  constructor(harness, db, label) {
    this.label = label;
    this.managed = harness.spawn(
      label,
      SERVER_BIN,
      ["--http", "--addr", "127.0.0.1:0", "--db", db],
      { stdio: ["ignore", "ignore", "pipe"] },
    );
    this.process = this.managed.process;
  }
  get log() {
    return this.managed.err;
  }
  async start() {
    const match = await this.managed.waitForOutput(
      `${this.label} startup`,
      /^Listening on http:\/\/127\.0\.0\.1:(\d+)$/m,
      BOOT_MS,
      { stream: "err" },
    );
    this.port = Number(match[1]);
    return this;
  }
  get url() {
    return `http://127.0.0.1:${this.port}`;
  }
  async kill() {
    await this.managed.kill("SIGKILL");
  }
}

class Proxy {
  constructor(harness, upstreamPort) {
    this.managed = harness.spawn(
      "drop proxy",
      "python3",
      ["-I", PROXY, "--upstream", `127.0.0.1:${upstreamPort}`, "--listen", "0"],
      { stdio: ["ignore", "pipe", "pipe"] },
    );
    this.process = this.managed.process;
  }
  async start() {
    // The port is on the first line and nowhere else.
    const firstLine = await this.managed.readLine("drop proxy startup", BOOT_MS);
    const match = /http:\/\/127\.0\.0\.1:(\d+)/.exec(firstLine ?? "");
    if (!match) {
      throw new Error(`the drop proxy did not report its port on its first line: ${JSON.stringify(firstLine)}`);
    }
    this.port = Number(match[1]);
    return this;
  }
  get url() {
    return `http://127.0.0.1:${this.port}`;
  }
  async admin(method, path, body, signal) {
    const response = await fetch(this.url + path, {
      method,
      body,
      signal: signal ?? AbortSignal.timeout(BOOT_MS),
    });
    return { status: response.status, text: await response.text() };
  }
  async state(signal) {
    return JSON.parse((await this.admin("GET", "/__state", undefined, signal)).text);
  }
  async stop() {
    await this.managed.terminate(2_000);
  }
}

/** An independent `server --stdio` process: a real external MCP agent. */
class McpStdio {
  constructor(harness, db) {
    this.managed = harness.spawn(
      "stdio agent",
      SERVER_BIN,
      ["--stdio", "--db", db, "--subject", "agent-stdio"],
      { stdio: ["pipe", "pipe", "ignore"] },
    );
    this.process = this.managed.process;
    this.nextId = 1;
  }
  send(method, params, id) {
    const frame = { jsonrpc: "2.0", method };
    if (params !== undefined) frame.params = params;
    if (id !== undefined) frame.id = id;
    this.process.stdin.write(JSON.stringify(frame) + "\n");
  }
  async result(id) {
    const line = await this.managed.readLine(`STDIO agent response #${id}`, BOOT_MS);
    assert(line !== null, `the STDIO agent closed before answering ${id}`);
    const response = JSON.parse(line);
    assert(response.id === id && !response.error, () => JSON.stringify(response));
    return response.result;
  }
  async initialize() {
    const id = this.nextId++;
    this.send(
      "initialize",
      { protocolVersion: PROTOCOL_VERSION, capabilities: {}, clientInfo: { name: "taskdesk-b3-e2e", version: "1" } },
      id,
    );
    await this.result(id);
    this.send("notifications/initialized");
    return this;
  }
  async rename(db, taskId, title, key) {
    const row = taskRow(db, taskId);
    const id = this.nextId++;
    this.send(
      "tools/call",
      {
        name: "tasks_update",
        arguments: {
          id: taskId,
          expected_revision: row.revision,
          title,
          status: row.status,
          priority: row.priority,
          needs_review: row.needs_review === 1,
        },
        _meta: { idempotencyKey: key },
      },
      id,
    );
    const result = await this.result(id);
    assert(result.isError === false, () => JSON.stringify(result));
    return result.structuredContent;
  }
  async stop() {
    try {
      this.process.stdin.end();
    } catch {
      // Ignore already-closed stdin.
    }
    await this.managed.terminate(2_000);
  }
}

// -- SQLite --------------------------------------------------------------------

function query(db, sql, ...params) {
  const connection = new DatabaseSync(db, { readOnly: true });
  try {
    return connection.prepare(sql).all(...params);
  } finally {
    connection.close();
  }
}

function taskRow(db, id) {
  return query(db, "SELECT title, status, priority, needs_review, revision, updated_by FROM tasks WHERE id = ?", id)[0];
}

function assertNoPlaintext(db, markers) {
  for (const suffix of ["", "-wal", "-shm"]) {
    const path = db + suffix;
    if (!existsSync(path)) continue;
    const raw = readFileSync(path);
    for (const marker of markers) {
      assert(raw.indexOf(Buffer.from(marker)) < 0, `the audit note ${marker} leaked into ${path}`);
    }
  }
}

async function createTask(baseUrl, key, body) {
  const response = await withTimeout(
    `createTask(${body.title})`,
    BOOT_MS,
    () =>
      fetch(baseUrl + "/tasks", {
        method: "POST",
        headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json", "Idempotency-Key": key },
        body: JSON.stringify(body),
        signal: AbortSignal.timeout(BOOT_MS),
      }),
  );
  const text = await response.text();
  assert(response.status === 201, `create ${body.title}: ${response.status} ${text}`);
  return JSON.parse(text);
}

/** One SQLite file, one server, one proxy, the seeded B3 targets. */
async function stack(harness, tmp, label) {
  const db = join(tmp, `${label}.db`);
  const http = await new Http(harness, db, `${label} server`).start();
  const proxy = await new Proxy(harness, http.port).start();
  const targets = {};
  for (const [name, body] of [
    ["ime", { title: "B3 IME target", priority: 2 }],
    ["review", { title: "B3 Review target", status: "open", needs_review: true, priority: 1 }],
    ["drop", { title: "B3 Drop target", priority: 3 }],
  ]) {
    targets[name] = await createTask(http.url, `b3-seed-${label}-${name}`, body);
  }
  const stdio = await new McpStdio(harness, db).initialize();
  return { harness, db, http, proxy, stdio, targets, extra: [] };
}

async function teardown(env) {
  if (!env) return;
  await env.harness.reapAll();
}

/** Kill the server mid-write, restart it on the same file, reopen the gate. */
async function restartBehindProxy(env, tmp, label) {
  await env.http.kill();
  assert(env.http.process.signalCode === "SIGKILL", "the server was not SIGKILLed");
  const next = await new Http(env.harness, env.db, `${label} server (restarted)`).start();
  env.extra.push(next);
  assert((await env.proxy.admin("POST", "/__upstream", `127.0.0.1:${next.port}`)).status === 200, "re-point upstream");
  assert((await env.proxy.admin("POST", "/__open_gate")).status === 200, "open the gate");
  return next;
}

/** The facts scenario 4 asserts about the lost write, read from SQLite. */
function lostWriteFacts(db, taskId) {
  const row = taskRow(db, taskId);
  const receipts = query(
    db,
    "SELECT subject, status, CAST(idem_key AS TEXT) AS idem_key FROM idempotency_receipts WHERE op_name = 'tasks_update' AND instr(payload_json, ?) > 0",
    row.title,
  );
  const [{ count: updateReceiptCount }] = query(
    db,
    "SELECT count(*) AS count FROM idempotency_receipts WHERE subject = ? AND op_name = 'tasks_update'",
    TOKEN,
  );
  const updates = query(
    db,
    "SELECT revision, actor FROM change_log WHERE task_id = ? AND kind = 'updated' ORDER BY seq",
    taskId,
  );
  return { row, receipts, updateReceiptCount, updates };
}

// -- macOS ---------------------------------------------------------------------

class Markers {
  constructor(managed) {
    this.managed = managed;
    this.lines = [];
  }
  /** The next B3 marker; every line read counts against one deadline. */
  async next(timeout = MARKER_MS) {
    const deadline = new Deadline("macOS host marker", timeout);
    for (;;) {
      const line = await this.managed.readLine("macOS host marker", deadline, { errors: "replace" });
      assert(line !== null, () => `the host exited (${this.managed.exitCode})\n${this.transcript()}`);
      this.lines.push(line);
      const match = /^(B3_[A-Z0-9_]+)(?: (.*))?$/.exec(line);
      if (!match) continue;
      if (match[1] === "B3_FAIL") throw new Error(`${line}\n${this.transcript()}`);
      return { tag: match[1], body: match[2] ? JSON.parse(match[2]) : {} };
    }
  }
  transcript() {
    return `--- stdout ---\n${this.lines.slice(-40).join("\n")}\n--- stderr ---\n${this.managed.err.slice(-4000)}`;
  }
}

async function verifyMac(tmp) {
  return await withHarness("b3-mac", async (harness) => {
    const env = await stack(harness, tmp, "mac");
    const child = harness.spawn(
      "macOS host",
      MAC_BIN,
      ["--verify-live", env.proxy.url, "--token", TOKEN, "--bundle", BUNDLE, "--db", env.db, "--server-bin", SERVER_BIN],
      { cwd: TSX, stdio: ["ignore", "pipe", "pipe"] },
    );
    const host = new Markers(child);
    const seen = {};
    const mcp = [];
    let lost;
    for (;;) {
      const { tag, body } = await host.next();
      console.log(`[mac] ${tag} ${JSON.stringify(body)}`);
      if (tag === "B3_MCP") {
        const started = Date.now();
        const written = await env.stdio.rename(env.db, body.task, body.title, `b3-mac-mcp-${mcp.length}`);
        mcp.push({ ...body, revision: written.revision, started });
        continue;
      }
      if (tag === "B3_MCP_SEEN") {
        mcp[mcp.length - 1].seenMs = Date.now() - mcp[mcp.length - 1].started;
      }
      if (tag === "B3_C0_STRESS") {
        const revision = taskRow(env.db, body.task).revision;
        assert(revision === body.revision, `mac C0: Save Task on ${body.clean_key} changed task revision ${body.revision} -> ${revision}`);
      }
      if (tag === "B3_AWAIT_RESTART") {
        lost = lostWriteFacts(env.db, body.task);
        lost.proxy = await env.proxy.state();
        await restartBehindProxy(env, tmp, "mac");
      }
      if (tag === "B3_C0_RECOVERY") {
        (seen.B3_C0_RECOVERY ??= []).push(body);
      } else {
        seen[tag] = body;
      }
      if (tag === "B3_PASS") {
        assert(body.bundle_errors === 0, `mac: ${body.bundle_errors} bundle calls failed`);
        break;
      }
    }
    const { code } = await child.waitForExit("macOS host exit", BOOT_MS);
    assert(code === 0, `the macOS host exited with ${code}`);
    const output = child.out + child.err;
    const nonce = seen.B3_READY.nonce;
    const markers = [`audit-conflict-${nonce}`, `audit-drop-${nonce}`, `audit-create-${nonce}`];
    for (const marker of markers) assert(!output.includes(marker), `the macOS host printed ${marker}`);
    assertNoPlaintext(env.db, markers);
    const after = lostWriteFacts(env.db, seen.B3_S4_REPLAYED.task);
    return summarize("mac", seen, mcp, lost, after, env);
  });
}

// -- shared assertions -----------------------------------------------------------

function summarize(platform, seen, mcp, lost, after, env) {
  const s1 = seen.B3_S1;
  // The macOS rig steps exactly once per wheel event; browsers may present an
  // extra frame around the burst, never fewer than one per wheel.
  const framesOk = platform === "mac" ? s1.frames === 240 : s1.frames >= 240;
  assert(framesOk && s1.scroll_js_entries === 0, `${platform} S1 scroll: ${JSON.stringify(s1)}`);
  assert(
    s1.click_action === "select_task" && s1.click_key === s1.expected_key && s1.click_js_entries === 1,
    `${platform} S1 click: ${JSON.stringify(s1)}`,
  );

  if (platform === "mac") {
    assert(seen.B3_C0_VANISHED?.save_rc === 0 && seen.B3_C0_VANISHED.bundle_errors === 0,
      `mac C0 vanished row: ${JSON.stringify(seen.B3_C0_VANISHED)}`);
    assert(seen.B3_C0_BATCH?.clicked && seen.B3_C0_BATCH.clicked !== seen.B3_C0_BATCH.kept,
      `mac C0 batched selection: ${JSON.stringify(seen.B3_C0_BATCH)}`);
    for (const status of ["409", "frozen"]) {
      assert(seen.B3_C0_RECOVERY?.some((entry) => entry.status === status && entry.steps === 2),
        `mac C0 recovery on ${status}: ${JSON.stringify(seen.B3_C0_RECOVERY)}`);
    }
  } else {
    const listWait = seen.B3_C0_LIST_WAIT;
    assert(listWait?.wire_raf_delta === 0 && listWait.backoff_raf_delta === 0 && listWait.retry_loaded,
      `web C0 list wait: ${JSON.stringify(listWait)}`);
    const emptyEdits = seen.B3_C0_EMPTY_EDITS;
    assert(emptyEdits?.clean && emptyEdits.from !== emptyEdits.to,
      `web C0 empty edits: ${JSON.stringify(emptyEdits)}`);
  }

  const idle = seen.B3_C0_IDLE;
  assert(platform === "mac" ? idle?.steps === 1 : idle?.raf_delta === 0, `${platform} C0 idle: ${JSON.stringify(idle)}`);
  const stress = seen.B3_C0_STRESS;
  assert(stress?.draft_kept && stress.pane === `${stress.clean_key} · no task to edit`,
    `${platform} C0 stress: ${JSON.stringify(stress)}`);

  const s2 = seen.B3_S2;
  assert(s2.discard_ime === 0 && s2.marked_kept === true, `${platform} S2 IME: ${JSON.stringify(s2)}`);
  assert(s2.marked_text.includes("ren wu"), `${platform} S2 marked text: ${s2.marked_text}`);
  assert(
    s2.draft_title_during_sync === "B3 IME target" && s2.dirty_before_sync === true && s2.draft_priority_after_sync === "4",
    `${platform} S2 dirty draft overwritten: ${JSON.stringify(s2)}`,
  );
  assert(mcp[0].seenMs < SSE_BUDGET_MS, `${platform} S2 SSE took ${mcp[0].seenMs} ms`);

  const s3 = seen.B3_S3;
  assert(s3.field_errors.some((e) => e.startsWith("/needs_review")), `${platform} S3: ${JSON.stringify(s3)}`);

  const keep = seen.B3_409_KEEP;
  const reload = seen.B3_409_RELOAD;
  assert(keep.secret_kept_through_conflict === true, `${platform} 409 keep: ${JSON.stringify(keep)}`);
  assert(reload.title === mcp[1].title, `${platform} 409 reload: ${JSON.stringify(reload)}`);

  // The lost write landed exactly once; the replay read its receipt back.
  assert(lost.proxy.dropped === 1, `${platform} S4 proxy: ${JSON.stringify(lost.proxy)}`);
  assert(lost.receipts.length === 1 && lost.receipts[0].subject === TOKEN, `${platform} S4 expected one receipt for the lost write from ${TOKEN}`);
  assert(after.receipts.length === 1 && after.receipts[0].idem_key === lost.receipts[0].idem_key, `${platform} S4 receipt changed after replay`);
  assert(after.updateReceiptCount === lost.updateReceiptCount, `${platform} S4 update receipts changed: ${lost.updateReceiptCount} -> ${after.updateReceiptCount}`);
  const maskedKey = seen.B3_AWAIT_RESTART.frozen_key_masked;
  assert(maskedKey?.startsWith("****") && !maskedKey.includes(lost.receipts[0].idem_key), `${platform} S4 frozen key was not masked`);
  const lostUpdates = after.updates.filter((u) => u.revision === lost.row.revision);
  assert(
    lostUpdates.length === 1 && lostUpdates[0].actor === TOKEN,
    `${platform} S4 change_log for r${lost.row.revision}: ${JSON.stringify(after.updates)}`,
  );
  assert(JSON.stringify(after.updates) === JSON.stringify(lost.updates), `${platform} S4 replay wrote again: ${JSON.stringify(after.updates)}`);
  assert(after.row.revision === lost.row.revision, `${platform} S4 revision moved: ${lost.row.revision} -> ${after.row.revision}`);
  assert(seen.B3_S4_REPLAYED.revision_after === lost.row.revision, `${platform} S4 replayed revision`);
  const pinned = seen.B3_S4_PINNED;
  assert(
    pinned && pinned.clicked !== pinned.task && pinned.selected === pinned.task && pinned.form_task === pinned.task,
    `${platform} S4 frozen write let the selection move: ${JSON.stringify(pinned)}`,
  );

  const imeSource = platform === "webkit" ? " (synthetic composition events)" : "";
  const lines = [
    `${platform} S1: 100,000 rows, ${s1.frames} scroll frames with ${s1.scroll_js_entries} JS entries; click -> ${s1.click_action}(${s1.click_key}) with ${s1.click_js_entries} JS entry`,
    `${platform} S2${imeSource}: MCP STDIO write reached the list in ${mcp[0].seenMs} ms (app-side ${s2.sync_ms} ms); discard_ime=${s2.discard_ime}; marked "${s2.marked_text}" kept; dirty draft (priority ${s2.draft_priority_after_sync}, title "${s2.draft_title_during_sync}") untouched`,
    `${platform} S3: 422 ${s3.field_errors.join(", ")}; ${platform === "mac" ? `NBAX v5 invalid nodes=${s3.nbax_invalid_nodes} (${s3.nbax_invalid_role}, flags 0x${(s3.nbax_flags >>> 0).toString(16)})` : `aria-invalid on ${s3.aria_invalid}`}`,
    `${platform} S4: 409 Keep -> r${keep.revision} (audit note kept, hidden), 409 Reload -> "${reload.title}"; dropped reply frozen (click on ${pinned.clicked} refused, pane and form stay on ${pinned.task}), server SIGKILLed + restarted, replay -> r${after.row.revision}, receipts=${after.receipts.length}, change_log updates for the lost write=1, audit note absent from SQLite/WAL`,
  ];
  if (platform === "mac") {
    const s5 = seen.B3_S5;
    assert(
      s5?.rounds === 1000 && s5.live_bytes_after_close === 0,
      `mac S5: ${JSON.stringify(s5)}`,
    );
  }
  if (seen.B3_S5) {
    const s5 = seen.B3_S5;
    lines.push(`${platform} S5: ${JSON.stringify(s5)}`);
  }
  const s6 = seen.B3_S6;
  assert(
    s6?.hit_js_entries === 1 && s6.miss_js_entries === 0 && s6.ime_js_entries === 0 &&
    s6.discard_ime === 0 && s6.marked_kept && s6.committed_text === "任务" &&
    s6.trap && s6.restored && s6.nbax_version === 5 && s6.keyboard_save && s6.palette_save &&
    s6.close_enter_kept_draft && s6.palette_input_reset && s6.palette_focus_commands,
    `${platform} S6: ${JSON.stringify(s6)}`,
  );
  lines.push(`${platform} S6: ${JSON.stringify(s6)}`);
  assert(seen.B3_DT1?.search_filter_theme_delete_resize_refresh && seen.B3_DT1.task,
    `${platform} DT1: ${JSON.stringify(seen.B3_DT1)}`);
  lines.push(`${platform} DT1: created and deleted ${seen.B3_DT1.task}, search and status filter, light/dark, resize, refresh`);
  assert(seen.B3_DT2?.collision_discard_receipts, `${platform} DT2: ${JSON.stringify(seen.B3_DT2)}`);
  lines.push(`${platform} DT2: retried conflict read, blocked collision replay, discarded draft, opened receipts`);
  return lines;
}

// -- main ----------------------------------------------------------------------

async function main() {
  assert(["chrome", "webkit", "all"].includes(browser), "--browser must be chrome, webkit or all");
  if (!flag("--skip-build")) build();
  const tmp = mkdtempSync(join(tmpdir(), "taskdesk-b3-"));
  const report = [];
  try {
    if (only !== "web") report.push(...(await verifyMac(tmp)));
    if (only !== "mac") {
      const { verifyWeb } = await import("./web/verify_web.mjs");
      const harness = { stack, teardown, restartBehindProxy, lostWriteFacts, assertNoPlaintext, summarize, TSX, TOKEN, WEB_WASM, SERVER_BIN };
      for (const engine of browser === "all" ? ["chrome", "webkit"] : [browser]) {
        report.push(...(await verifyWeb(tmp, harness, engine)));
      }
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  console.log("\nB3 E2E PASS");
  for (const line of report) console.log("  " + line);
}

export { Http, Markers, McpStdio, Proxy };

// Real paths on both sides: run through a symlink or /var (-> /private/var on macOS), a lexical
// comparison would skip main() and exit 0.
if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  main().catch((error) => {
    console.error(`B3 E2E FAILED: ${error?.stack ?? error}`);
    process.exit(1);
  });
}
