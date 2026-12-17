import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { accessSync, constants, existsSync, mkdtempSync, readFileSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const nativebit = resolve(root, "../nativebit");
const server = "_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe";
const macHost = "clients/tsx/_build/release/taskdesk_tsx.exe";
const webWasm = "clients/tsx/_build/release/taskdesk_tsx.wasm";
const bundle = "clients/tsx/dist/app.bundle.js";
const chrome = process.env.CHROME_PATH ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const b3 = "clients/tsx/verify_b3_e2e.mjs";
const b4 = "clients/tsx/verify_b4_startup.mjs";
const processPattern = [
  "taskdesk_server/cmd/main", "drop_proxy[.]py", "serve_web[.]mjs",
  "taskdesk_tsx[.]exe", "nativebit-chrome-",
].join("|");

function accessible(path, mode = constants.R_OK) {
  try {
    accessSync(path, mode);
    return true;
  } catch {
    return false;
  }
}

function matchingPids() {
  const result = spawnSync("pgrep", ["-f", processPattern], {
    encoding: "utf8",
    timeout: 5000,
  });
  if (result.error) throw result.error;
  assert.ok([0, 1].includes(result.status), result.stderr);
  return result.stdout.trim().split(/\s+/).filter(Boolean);
}

function processCommand(pid) {
  const result = spawnSync("ps", ["-ww", "-p", pid, "-o", "args="], {
    encoding: "utf8",
    timeout: 5000,
  });
  if (result.error) throw result.error;
  assert.ok([0, 1].includes(result.status), result.stderr);
  return result.stdout.trim();
}

async function exerciseFault(args, fault, expected) {
  const dir = mkdtempSync(join(tmpdir(), "taskdesk-fault-"));
  try {
    const before = new Set(matchingPids());
    const env = { ...process.env, TMPDIR: dir, NB_HARNESS_FAULT: fault };
    delete env.CLAUDECODE;
    delete env.AI_AGENT;
    const result = spawnSync(process.execPath, args, {
      cwd: root,
      env,
      encoding: "utf8",
      timeout: 90_000,
      killSignal: "SIGKILL",
    });

    let remaining;
    for (let attempt = 0; attempt < 100; attempt++) {
      remaining = matchingPids()
        .filter((pid) => !before.has(pid))
        .map((pid) => `${pid}: ${processCommand(pid)}`)
        .filter((cmd) => cmd.includes(root) || cmd.includes(basename(dir)));
      if (!remaining.length) break;
      await delay(25);
    }
    assert.deepEqual(remaining, [], `processes leaked after ${fault}`);
    if (result.error) throw result.error;
    const output = result.stdout + result.stderr;
    assert.equal(result.status, 1, output);
    assert.match(output, expected);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("Node harness is byte-identical in the sibling NativeBit checkout", (t) => {
  if (!existsSync(nativebit)) return t.skip("sibling NativeBit checkout unavailable");
  assert.deepEqual(
    readFileSync(join(root, "scripts/proc_harness.mjs")),
    readFileSync(join(nativebit, "scripts/proc_harness.mjs")),
  );
});

const b3Mac = [b3, "--skip-build", "--only", "mac"];
const b3Web = [b3, "--skip-build", "--only", "web", "--browser", "chrome"];
const b4Headless = [b4, "--headless-only"];
const macFiles = [server, macHost, bundle];
const webFiles = [server, webWasm, bundle];

for (const [args, files, fault, expected] of [
  [b3Mac, macFiles, "fail_after_spawn:drop proxy", /HarnessFaultError: injected harness fault \(fail_after_spawn\): drop proxy/],
  [b3Mac, macFiles, "timeout:drop proxy startup", /HarnessTimeoutError: drop proxy startup timed out/],
  [b3Web, webFiles, "fail_after_n_spawns:2", /HarnessFaultError: injected harness fault \(fail_after_n_spawns\): spawn #2 \(drop proxy\)/],
  [b3Web, webFiles, "fail_after_spawn:serve_web", /HarnessFaultError: injected harness fault \(fail_after_spawn\): serve_web/],
  [b3Web, webFiles, "timeout:serve_web startup", /HarnessTimeoutError: serve_web startup timed out/],
  [b3Web, [...webFiles, chrome, "../nativebit/scripts/chrome_page.mjs"], "timeout:CDP Page.enable", /HarnessTimeoutError: CDP Page.enable timed out/],
  [b4Headless, macFiles, "fail_after_spawn:headless host", /injected harness fault \(fail_after_spawn\): headless host/],
  [b4Headless, macFiles, "timeout:headless host startup probe", /headless host startup probe timed out/],
]) {
  test(`${args.join(" ")} cleans up after ${fault}`, async (t) => {
    if (process.platform === "win32") return t.skip("requires POSIX pgrep and ps");
    if (files === macFiles && process.platform !== "darwin") {
      return t.skip("macOS host required");
    }
    const missing = files.filter((path) => {
      const mode = path === chrome || path.endsWith(".exe") ? constants.X_OK : constants.R_OK;
      return !accessible(resolve(root, path), mode);
    });
    if (missing.length) {
      return t.skip(`build required or dependency missing: ${missing.join(", ")}`);
    }
    await exerciseFault(args, fault, expected);
  });
}

// -- line protocol of the B3 verifier (review findings B1 and B2) ---------------------------------

const { Markers, McpStdio, Proxy } = await import("../clients/tsx/verify_b3_e2e.mjs");
const { withHarness } = await import("./proc_harness.mjs");

/** A verifier object whose child is `source` run by Node instead of the real program. */
function fake(cls, harness, source) {
  const managed = harness.spawn("fake", process.execPath, ["-e", source], { stdio: ["pipe", "pipe", "pipe"] });
  return Object.assign(Object.create(cls.prototype), { managed, process: managed.process, nextId: 1 });
}

test("B1: the drop proxy port is taken from its first line only", async () => {
  await withHarness("b1-proxy", async (harness) => {
    const late = fake(Proxy, harness, `console.log("unexpected"); console.log("drop_proxy listening on http://127.0.0.1:34015")`);
    await assert.rejects(late.start(), /did not report its port on its first line: "unexpected"/);
    const first = fake(Proxy, harness, `console.log("drop_proxy listening on http://127.0.0.1:34015")`);
    assert.equal((await first.start()).port, 34015);
  });
});

test("B1: an MCP reply needs its newline and valid UTF-8", async () => {
  await withHarness("b1-mcp", async (harness) => {
    const truncated = fake(McpStdio, harness, `process.stdout.write('{"jsonrpc":"2.0","id":3,"result":{}}')`);
    await assert.rejects(truncated.result(3), /the STDIO agent closed before answering 3/);
    const invalid = fake(McpStdio, harness, `process.stdout.write(Buffer.concat([Buffer.from('{"id":3,"result":{"x":"'), Buffer.from([0xff]), Buffer.from('"}}\\n')]))`);
    await assert.rejects(invalid.result(3), TypeError);
  });
});

test("B1: a host marker without its newline at EOF is not a marker", async () => {
  await withHarness("b1-marker", async (harness) => {
    const host = fake(Markers, harness, `process.stdout.write('B3_PASS {"bundle_errors":0}')`);
    await assert.rejects(new Markers(host.managed).next(5_000), /the host exited/);
  });
});

test("B2: unrelated host lines cannot extend the marker deadline", async () => {
  await withHarness("b2-noise", async (harness) => {
    const host = fake(Markers, harness, `setInterval(() => console.log("noise"), 1); setTimeout(() => console.log("B3_PASS {}"), 400)`);
    const started = performance.now();
    await assert.rejects(new Markers(host.managed).next(100), /macOS host marker timed out after 100 ms/);
    assert.ok(performance.now() - started < 350, `next(100) took ${performance.now() - started} ms`);
  });
});

test("second review B-2: the B3 verifier runs main() when started through a symlink or /var", (t) => {
  // tmpdir() is under /var on macOS, a symlink to /private/var; elsewhere the directory symlink
  // alone exercises the same mismatch.
  const directory = mkdtempSync(join(tmpdir(), "taskdesk-b3-entry-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const linkedRoot = join(directory, "taskdesk");
  symlinkSync(root, linkedRoot, "dir");
  const linkedFile = join(directory, "verify_b3_e2e.mjs");
  symlinkSync(join(root, b3), linkedFile);
  for (const entry of [join(linkedRoot, b3), linkedFile]) {
    const result = spawnSync(process.execPath, [entry, "--skip-build", "--browser", "bogus"], {
      encoding: "utf8",
      timeout: 30_000,
    });
    assert.equal(result.status, 1, `${entry}: ${result.stdout}${result.stderr}`);
    assert.match(result.stderr, /--browser must be chrome, webkit or all/);
  }
});
