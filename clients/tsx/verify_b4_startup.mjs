#!/usr/bin/env node
// Wave B4 startup gate on the stripped release `taskdesk_tsx.exe`.
//
//   node clients/tsx/verify_b4_startup.mjs [--runs 7] [--headless-only]
//
// The gate is the WINDOWED cold start (`--startup-window`): the real run_gui
// path with an NSWindow and its Metal layer. The measured frame is the first
// real presentation, the first nonzero `present_timestamps().first_present_ns`
// (the host resubmits skipped drawables, as examples/workbench/p36_bench.mbt
// does). The first Accepted submit is reported as a breakdown line only. It
// needs a GUI session, so CI passes --headless-only.
//
// The headless probe (`--startup-probe`, recorder window, no NSWindow/Metal)
// is the secondary line, and the source of the QuickJS init samples
// (JsRuntime::new, 100 per process, pooled across processes).
//
// Every launch counts, the first (coldest) included. External time is spawn()
// to the host's *_FIRST_FRAME line reaching this process. A launch at or over
// 250 ms fails the gate; the init p50 over the pooled samples must be < 1 ms.
//
// Precondition: run it on a binary that has already been executed once since
// build_release.sh signed it. The first exec of a newly signed binary pays a
// one-time code-signing policy check before `main` (about 300 ms on an M5 Max),
// which is an install-time cost, not the app's cold start.
//
// Every child (server and host) is owned by `Child` from the moment it is
// spawned: stdout is read to `close` before parsing, spawn errors become
// rejections without spawnargs or the bearer token, every wait has a parent
// deadline that kills and reaps, and `finally`/SIGINT/SIGTERM reap all.

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { ProcessHarness, withTimeout } from "../../scripts/proc_harness.mjs";

const TSX = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(TSX, "../..");
const SERVER_BIN = join(ROOT, "_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe");
const MAC_BIN = join(TSX, "_build/release/taskdesk_tsx.exe");
const BUNDLE = join(TSX, "dist/app.bundle.js");
const TOKEN = "human-alice";
const FIRST_FRAME_BUDGET_MS = 250;
const INIT_P50_BUDGET_MS = 1;
const SERVER_START_MS = 20_000;
const PROBE_MS = 15_000;

const args = process.argv.slice(2);
const runs = args.includes("--runs") ? Number(args[args.indexOf("--runs") + 1]) : 7;
const headlessOnly = args.includes("--headless-only");
const f = (x) => x.toFixed(2);
const sorted = (xs) => [...xs].sort((a, b) => a - b);
const median = (xs) => sorted(xs)[Math.floor((xs.length - 1) / 2)];
const percentile = (xs, p) => sorted(xs)[Math.round((xs.length - 1) * p)];

const clean = (text) => String(text).split(TOKEN).join("***");
function fail(message) {
  throw new Error(clean(message));
}

// -- children --------------------------------------------------------------------

const harness = new ProcessHarness("b4-startup");

async function startServer(db) {
  const server = harness.spawn(
    "server",
    SERVER_BIN,
    ["--http", "--addr", "127.0.0.1:0", "--db", db],
    { stdio: ["ignore", "ignore", "pipe"], redact: clean },
  );
  const [, port] = await server.waitForOutput(
    "server startup",
    /^Listening on http:\/\/127\.0\.0\.1:(\d+)$/m,
    SERVER_START_MS,
    { stream: "err" },
  );
  server.url = `http://127.0.0.1:${port}`;
  return server;
}

async function seed(url) {
  for (let i = 0; i < 3; i++) {
    const response = await withTimeout(
      `seed task #${i}`,
      10_000,
      () =>
        fetch(url + "/tasks", {
          method: "POST",
          headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json", "Idempotency-Key": `b4-seed-${i}` },
          body: JSON.stringify({ title: `B4 startup ${i}`, priority: 2 }),
          signal: AbortSignal.timeout(10_000),
        }),
      { redact: clean },
    );
    if (response.status !== 201) fail(`seed ${i}: ${response.status} ${await response.text()}`);
  }
}

const NUMBERS = {
  headless: ["app_ready_ms", "first_frame_ms", "list_ready_ms", "init_first_ms", "init_p50_ms", "init_p95_ms"],
  windowed: ["context_ms", "window_ms", "shaper_show_ms", "metrics_ms", "app_ms", "host_ms", "first_step_ms", "first_accepted_ms", "first_present_ms"],
};

/** One launch: stdout read to `close`, then exactly one summary line, validated. */
async function probe(url, windowed) {
  const prefix = windowed ? "B4W" : "B4";
  const label = windowed ? "windowed host" : "headless host";
  const child = harness.spawn(
    label,
    MAC_BIN,
    [windowed ? "--startup-window" : "--startup-probe", url, "--token", TOKEN, "--bundle", BUNDLE],
    { cwd: TSX, stdio: ["ignore", "pipe", "pipe"], mark: new RegExp(`^${prefix}_FIRST_FRAME `, "m"), redact: clean },
  );
  try {
    const { code, signal } = await child.waitForExit(`${label} startup probe`, PROBE_MS);
    if (code !== 0) fail(`${child.label} exited ${code ?? signal}\n${child.tail(600)}`);
    const lines = child.out.split("\n").filter((l) => l.startsWith(`${prefix}_STARTUP `));
    if (child.markAt === undefined) fail(`${child.label} printed no ${prefix}_FIRST_FRAME line\n${child.tail(600)}`);
    if (lines.length !== 1) fail(`${child.label} printed ${lines.length} ${prefix}_STARTUP lines\n${child.tail(600)}`);
    let summary;
    try {
      summary = JSON.parse(lines[0].slice(lines[0].indexOf(" ") + 1));
    } catch (error) {
      fail(`${child.label} summary is not JSON (${error.message}): ${lines[0].slice(0, 200)}`);
    }
    const keys = NUMBERS[windowed ? "windowed" : "headless"];
    for (const key of keys) {
      if (!Number.isFinite(summary[key])) fail(`${child.label} summary lacks a finite ${key}`);
    }
    if (!windowed && !(Array.isArray(summary.init_samples_ms) && summary.init_samples_ms.length >= 50 && summary.init_samples_ms.every(Number.isFinite))) {
      fail(`${child.label} summary lacks >= 50 finite init samples`);
    }
    return { external_ms: child.markAt, ...summary };
  } finally {
    await child.reap();
  }
}

// -- main ------------------------------------------------------------------------

const tmp = mkdtempSync(join(tmpdir(), "taskdesk-b4-"));
let server;
const problems = [];
try {
  server = await startServer(join(tmp, "startup.db"));
  await seed(server.url);

  if (!headlessOnly) {
    const w = [];
    for (let i = 0; i < runs; i++) {
      const r = await probe(server.url, true);
      w.push(r);
      console.log(
        `windowed launch ${i + 1}: first PRESENT external ${f(r.external_ms)} ms (host ${f(r.first_present_ms)}); first Accepted ${f(r.first_accepted_ms)} ms; resubmits ${r.resubmits ?? 0} | host phases: ctx ${f(r.context_ms)} win ${f(r.window_ms)} show ${f(r.shaper_show_ms)} metrics ${f(r.metrics_ms)} app ${f(r.app_ms)} host ${f(r.host_ms)} step ${f(r.first_step_ms)}`,
      );
    }
    const ext = w.map((r) => r.external_ms);
    console.log(
      `WINDOWED first present, all ${runs} launches counted: median ${f(median(ext))} ms, range ${f(Math.min(...ext))}-${f(Math.max(...ext))} ms (budget < ${FIRST_FRAME_BUDGET_MS} on every launch); first Accepted median ${f(median(w.map((r) => r.first_accepted_ms)))} ms (breakdown only)`,
    );
    const phase = (key, prev) => median(w.map((r) => r[key] - (prev ? r[prev] : 0)));
    console.log(
      `  breakdown (median ms): exec+dyld+pipe ${f(median(w.map((r) => r.external_ms - r.first_present_ms)))} | AppContext ${f(phase("context_ms"))} | NSWindow+Metal layer ${f(phase("window_ms", "context_ms"))} | shaper+show ${f(phase("shaper_show_ms", "window_ms"))} | App::new (bundle load + QuickJS) ${f(phase("app_ms", "metrics_ms"))} | first step (QuickJS mount + frame) ${f(phase("first_step_ms", "host_ms"))} | first Accepted -> first present ${f(median(w.map((r) => r.first_present_ms - r.first_accepted_ms)))}`,
    );
    w.forEach((r, i) => {
      if (!(r.external_ms < FIRST_FRAME_BUDGET_MS)) problems.push(`windowed launch ${i + 1}: first present ${f(r.external_ms)} ms >= ${FIRST_FRAME_BUDGET_MS} ms`);
    });
  } else {
    console.log("windowed gate skipped (--headless-only): needs a GUI session");
  }

  const results = [];
  for (let i = 0; i < runs; i++) {
    const r = await probe(server.url, false);
    results.push(r);
    console.log(
      `headless launch ${i + 1}: first_frame external ${f(r.external_ms)} ms, host ${f(r.first_frame_ms)} ms (app ready ${f(r.app_ready_ms)}), list ${f(r.list_ready_ms)} ms; init first ${f(r.init_first_ms)} ms`,
    );
    if (!(r.external_ms < FIRST_FRAME_BUDGET_MS)) problems.push(`headless launch ${i + 1}: first frame ${f(r.external_ms)} ms >= ${FIRST_FRAME_BUDGET_MS} ms`);
  }
  const pooled = results.flatMap((r) => r.init_samples_ms);
  const initP50 = percentile(pooled, 0.5);
  const initP95 = percentile(pooled, 0.95);
  const hext = results.map((r) => r.external_ms);
  console.log(
    `HEADLESS (no NSWindow/Metal), all ${runs} launches: first frame median ${f(median(hext))} ms external (range ${f(Math.min(...hext))}-${f(Math.max(...hext))}), ${f(median(results.map((r) => r.first_frame_ms)))} ms in-host`,
  );
  console.log(
    `QuickJS runtime+context init, ${pooled.length} pooled samples from ${runs} processes: p50 ${initP50.toFixed(3)} ms (budget < ${INIT_P50_BUDGET_MS}), p95 ${initP95.toFixed(3)} ms, max ${Math.max(...pooled).toFixed(3)} ms`,
  );
  if (!(initP50 < INIT_P50_BUDGET_MS)) problems.push(`QuickJS init p50 ${initP50.toFixed(3)} ms >= ${INIT_P50_BUDGET_MS} ms`);
} catch (error) {
  problems.push(clean(error.message));
} finally {
  await harness.reapAll();
  rmSync(tmp, { recursive: true, force: true });
}
if (problems.length) {
  console.error(`B4 STARTUP FAILED:\n  ${problems.join("\n  ")}`);
  process.exitCode = 1;
} else {
  console.log("B4 STARTUP PASS");
}
