import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { accessSync, constants, existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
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
