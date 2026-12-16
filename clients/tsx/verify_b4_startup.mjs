#!/usr/bin/env node
// Wave B4 startup gate on the stripped release `taskdesk_tsx.exe`.
//
//   node clients/tsx/verify_b4_startup.mjs [--runs 7]
//
// Per run the host (`--startup-probe`) is spawned against a live, seeded
// `taskdesk/server`. Two first-frame figures are taken:
//   external_ms  spawn() -> the host's B4_FIRST_FRAME line reaching this
//                process (includes exec, dyld and pipe latency; the gate).
//   host_ms      `main` entry -> first Accepted frame, from the host's own
//                monotonic clock (excludes exec/dyld).
// The first frame is the first Accepted frame after mount on the recorder
// window the live verifier uses; no native window or GPU surface is created.
// Init is JsRuntime::new() (QuickJS runtime + context), 100 iterations per run
// with the cold first iteration included.
//
// Gates (plan section 7): first frame < 250 ms and init p50 < 1 ms, each as
// the median across runs; every run is printed.

import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { performance } from "node:perf_hooks";

const TSX = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(TSX, "../..");
const SERVER_BIN = join(ROOT, "_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe");
const MAC_BIN = join(TSX, "_build/release/taskdesk_tsx.exe");
const BUNDLE = join(TSX, "dist/app.bundle.js");
const TOKEN = "human-alice";
const FIRST_FRAME_BUDGET_MS = 250;
const INIT_P50_BUDGET_MS = 1;

const args = process.argv.slice(2);
const runs = args.includes("--runs") ? Number(args[args.indexOf("--runs") + 1]) : 7;
const median = (xs) => [...xs].sort((a, b) => a - b)[Math.floor((xs.length - 1) / 2)];

function fail(message) {
  throw new Error(message);
}

async function startServer(db) {
  const child = spawn(SERVER_BIN, ["--http", "--addr", "127.0.0.1:0", "--db", db], {
    stdio: ["ignore", "ignore", "pipe"],
  });
  let log = "";
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk) => (log += chunk));
  const deadline = Date.now() + 20_000;
  while (Date.now() < deadline) {
    const match = /^Listening on http:\/\/127\.0\.0\.1:(\d+)$/m.exec(log);
    if (match) return { child, url: `http://127.0.0.1:${match[1]}` };
    if (child.exitCode !== null) fail(`server exited:\n${log}`);
    await new Promise((done) => setTimeout(done, 10));
  }
  fail("the server never reported its port");
}

async function seed(url) {
  for (let i = 0; i < 3; i++) {
    const response = await fetch(url + "/tasks", {
      method: "POST",
      headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json", "Idempotency-Key": `b4-seed-${i}` },
      body: JSON.stringify({ title: `B4 startup ${i}`, priority: 2 }),
    });
    if (response.status !== 201) fail(`seed ${i}: ${response.status} ${await response.text()}`);
  }
}

function probe(url) {
  return new Promise((done, reject) => {
    const started = performance.now();
    const child = spawn(MAC_BIN, ["--startup-probe", url, "--token", TOKEN, "--bundle", BUNDLE], {
      cwd: TSX,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let out = "";
    let err = "";
    let externalMs;
    child.stderr.on("data", (chunk) => (err += chunk));
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      if (externalMs === undefined && /^B4_FIRST_FRAME /m.test(out + chunk)) externalMs = performance.now() - started;
      out += chunk;
    });
    child.on("exit", (code) => {
      const line = out.split("\n").find((l) => l.startsWith("B4_STARTUP "));
      if (code !== 0 || !line || externalMs === undefined) {
        return reject(new Error(`probe exited ${code}\n${out}\n${err}`));
      }
      done({ external_ms: externalMs, ...JSON.parse(line.slice("B4_STARTUP ".length)) });
    });
  });
}

const tmp = mkdtempSync(join(tmpdir(), "taskdesk-b4-"));
let server;
try {
  server = await startServer(join(tmp, "startup.db"));
  await seed(server.url);
  await probe(server.url); // one discarded run warms the file cache for the binary
  const results = [];
  for (let i = 0; i < runs; i++) {
    const r = await probe(server.url);
    results.push(r);
    const f = (x) => x.toFixed(2);
    console.log(
      `run ${i + 1}: first_frame external ${f(r.external_ms)} ms, host ${f(r.first_frame_ms)} ms (app ready ${f(r.app_ready_ms)}), list ${f(r.list_ready_ms)} ms; init first ${f(r.init_first_ms)} p50 ${f(r.init_p50_ms)} p95 ${f(r.init_p95_ms)} max ${f(r.init_max_ms)} ms`,
    );
  }
  const first = median(results.map((r) => r.external_ms));
  const firstHost = median(results.map((r) => r.first_frame_ms));
  const initP50 = median(results.map((r) => r.init_p50_ms));
  const initP95 = median(results.map((r) => r.init_p95_ms));
  console.log(
    `median of ${runs}: first frame ${first.toFixed(1)} ms external (budget ${FIRST_FRAME_BUDGET_MS}), ${firstHost.toFixed(1)} ms in-host; QuickJS init p50 ${initP50.toFixed(3)} ms (budget ${INIT_P50_BUDGET_MS}), p95 ${initP95.toFixed(3)} ms`,
  );
  const problems = [];
  if (!(first < FIRST_FRAME_BUDGET_MS)) problems.push(`first frame ${first.toFixed(1)} ms >= ${FIRST_FRAME_BUDGET_MS} ms`);
  if (!(initP50 < INIT_P50_BUDGET_MS)) problems.push(`QuickJS init p50 ${initP50.toFixed(3)} ms >= ${INIT_P50_BUDGET_MS} ms`);
  if (problems.length) fail(problems.join("; "));
  console.log("B4 STARTUP PASS");
} catch (error) {
  console.error(`B4 STARTUP FAILED: ${error.message}`);
  process.exitCode = 1;
} finally {
  server?.child.kill("SIGKILL");
  rmSync(tmp, { recursive: true, force: true });
}
