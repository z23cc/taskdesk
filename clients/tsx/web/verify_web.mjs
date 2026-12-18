// The Web half of verify_b3_e2e.mjs runs the live scenarios in Chrome and
// Playwright WebKit. Field edits through assistive technology use the AX mirror.

import { access } from "node:fs/promises";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { pathToFileURL } from "node:url";
import { sleep, waitUntil, withHarness, withTimeout } from "../../../scripts/proc_harness.mjs";

const CHROME = process.env.CHROME_PATH ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const BUDGET_MS = 1_000;
const LIFECYCLE_COUNT = 1_000;
const VIEWPORT = { width: 1200, height: 800 };
const COMMAND_TIMEOUT_MS = 30_000;

// Sample the header of the packet the live Wasm host gives the AX mirror.
const OBSERVE_NBAX = `(() => {
  const instantiate = WebAssembly.instantiate;
  WebAssembly.instantiate = (module, imports) => {
    const publish = imports?.host?.publish_ax_snapshot;
    if (!publish) return instantiate(module, imports);
    WebAssembly.instantiate = instantiate;
    imports.host.publish_ax_snapshot = (packed, length) => {
      const result = publish(packed, length);
      if (length >= 6 && packed.startsWith("\\u424e\\u5841")) {
        globalThis.__b3NbaxVersion = packed.charCodeAt(2);
      }
      return result;
    };
    return instantiate(module, imports);
  };
})();`;

const HELPERS = `globalThis.__b3 = (() => {
  const mirror = document.querySelector("#mirror");
  const canvas = document.querySelector("#surface");
  const frame = () => new Promise((done) => requestAnimationFrame(() => done()));
  const nodes = () => [...mirror.querySelectorAll("[data-nb-id]")];
  const label = (el) => el.getAttribute("aria-label") ?? "";
  function rect(el) {
    let x = 0, y = 0;
    for (let at = el; at && at !== mirror; at = at.parentElement) {
      x += parseFloat(at.style.left) || 0;
      y += parseFloat(at.style.top) || 0;
    }
    return { x, y, w: parseFloat(el.style.width), h: parseFloat(el.style.height) };
  }
  function centre(el) {
    const r = rect(el), c = canvas.getBoundingClientRect();
    return { x: c.x + r.x + r.w / 2, y: c.y + r.y + r.h / 2 };
  }
  const byLabel = (text) => nodes().find((el) => label(el) === text && !el.getAttribute("role"));
  function fieldAfter(text) {
    const all = nodes(), at = all.indexOf(byLabel(text));
    return all.slice(at + 1).find((el) => ["textbox", "checkbox"].includes(el.getAttribute("role")));
  }
  const button = (text) => nodes().find((el) => el.getAttribute("role") === "button" && label(el) === text);
  const option = (prefix) => nodes().find((el) => el.getAttribute("role") === "option" && label(el).startsWith(prefix));
  const options = () => nodes().filter((el) => el.getAttribute("role") === "option");
  const list = () => nodes().find((el) => el.getAttribute("role") === "listbox");
  function setValue(el, text) {
    el.textContent = text;
    el.dispatchEvent(new InputEvent("input", { bubbles: true }));
  }
  return { frame, nodes, rect, centre, byLabel, fieldAfter, button, option, options, list, setValue };
})(); true`;

// Each round gets a fresh Wasm instance and a fresh bundle module instance
// (a distinct query string), with the page's real shaper and renderer on a
// detached canvas; input, IME and AX imports are inert. The rounds run in
// batches so that each evaluate stays well under COMMAND_TIMEOUT_MS on a slow
// CI runner.
const LIFECYCLE_BATCH = 50;
const LIFECYCLE_SETUP = `(async () => {
  const { instantiateTsxApp } = await import("/platform/web_signal/js/nb_tsx_web_host.mjs");
  const { createShaper } = await import("/platform/web/js/nb_text_shaper.mjs");
  const { createRenderer } = await import("/platform/web/js/nb_canvas_renderer.mjs");
  const bytes = await (await fetch("/taskdesk_tsx.wasm")).arrayBuffer();
  const module = await WebAssembly.compile(bytes, { builtins: ["js-string"], importedStringConstants: "_" });
  const templatesJson = await (await fetch("/dist/row_templates.ir.json")).text();
  const needed = WebAssembly.Module.imports(module)
    .filter((entry) => entry.module === "host" && entry.kind === "function" && !entry.name.startsWith("nb_app_"))
    .map((entry) => entry.name);
  globalThis.__b5 = {
    instantiateTsxApp, createShaper, createRenderer, module, templatesJson, needed,
    rounds: 0, peak: { handles: 0, nodes: 0 }, after_dispose: { handles: 0, nodes: 0 },
  };
  return true;
})()`;
const LIFECYCLE_RESULT = `(() => {
  const { rounds, peak, after_dispose } = globalThis.__b5;
  delete globalThis.__b5;
  return { rounds, peak, after_dispose };
})()`;
const lifecycleRounds = (from, to) => `(async () => {
  const { instantiateTsxApp, createShaper, createRenderer, module, templatesJson, needed, peak, after_dispose } = globalThis.__b5;
  for (let round = ${from}; round < ${to}; round++) {
    if (round !== globalThis.__b5.rounds) throw new Error("round " + round + ": expected round " + globalThis.__b5.rounds);
    const { default: app } = await import("/dist/app.bundle.js?round=" + round);
    const canvas = document.createElement("canvas");
    const shaper = createShaper(), renderer = createRenderer(canvas, shaper);
    const imports = { ...shaper.imports, ...renderer.imports };
    for (const name of needed) if (typeof imports[name] !== "function") imports[name] = () => 0;
    const session = await instantiateTsxApp(module, { app, templatesJson, imports });
    const rc = session.mount();
    if (rc !== 0) throw new Error("round " + round + ": mount returned " + rc);
    session.step(1120, 720, 1);
    peak.handles = Math.max(peak.handles, session.stat(6));
    peak.nodes = Math.max(peak.nodes, session.stat(7));
    session.dispose();
    after_dispose.handles = session.stat(6);
    after_dispose.nodes = session.stat(7);
    if (after_dispose.handles !== 0 || after_dispose.nodes !== 0) {
      throw new Error("round " + round + ": after dispose " + JSON.stringify(after_dispose));
    }
    globalThis.__b5.rounds = round + 1;
  }
  return true;
})()`;

async function withChrome(tsx, exercise) {
  await access(CHROME).catch(() => {
    throw new Error(`Chrome not found at ${CHROME} (set CHROME_PATH)`);
  });
  const nativebit = resolve(tsx, "../../../nativebit");
  const { withChromePage } = await import(pathToFileURL(join(nativebit, "scripts/chrome_page.mjs")));
  let report;
  await withChromePage(CHROME, async (call) => {
    await call("Page.enable");
    await call("Runtime.enable");
    await call("Page.addScriptToEvaluateOnNewDocument", { source: OBSERVE_NBAX });
    await call("Emulation.setDeviceMetricsOverride", { ...VIEWPORT, deviceScaleFactor: 1, mobile: false });
    report = await exercise({
      async ev(expression) {
        const result = await call("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
        if (result.exceptionDetails) {
          throw new Error(`${expression.slice(0, 120)}: ${result.exceptionDetails.exception?.description ?? JSON.stringify(result.exceptionDetails)}`);
        }
        return result.result.value;
      },
      navigate: (url) => call("Page.navigate", { url }),
      async click(x, y) {
        for (const type of ["mouseMoved", "mousePressed", "mouseReleased"]) {
          await call("Input.dispatchMouseEvent", { type, x, y, button: "left", buttons: type === "mousePressed" ? 1 : 0, clickCount: 1 });
        }
      },
      wheel: (x, y) => call("Input.dispatchMouseEvent", { type: "mouseWheel", x, y, deltaX: 0, deltaY: 120 }),
      async key(key, code, virtualKey, modifier) {
        const modifiers = { Shift: 8, Control: 2, Meta: 4 }[modifier] ?? 0;
        for (const type of ["rawKeyDown", "keyUp"]) {
          await call("Input.dispatchKeyEvent", { type, key, code, windowsVirtualKeyCode: virtualKey, modifiers });
        }
      },
      async type(text) {
        for (const ch of text) {
          const code = /[a-z]/i.test(ch) ? "Key" + ch.toUpperCase() : /[0-9]/.test(ch) ? "Digit" + ch : ch === "-" ? "Minus" : "";
          await call("Input.dispatchKeyEvent", { type: "keyDown", key: ch, code, text: ch, unmodifiedText: ch });
          await call("Input.dispatchKeyEvent", { type: "keyUp", key: ch, code });
        }
      },
      mark: (text) => call("Input.imeSetComposition", { text, selectionStart: text.length, selectionEnd: text.length }),
      commit: (text) => call("Input.insertText", { text }),
    });
  }, COMMAND_TIMEOUT_MS);
  return report;
}

async function withWebKit(harness, exercise) {
  const modulePath = process.env.PLAYWRIGHT_MODULE;
  if (!modulePath) throw new Error("Set PLAYWRIGHT_MODULE to the installed Playwright entry point to run WebKit");
  const { webkit } = await import(pathToFileURL(modulePath));
  const browser = await withTimeout("WebKit launch", COMMAND_TIMEOUT_MS, () => webkit.launch({ timeout: COMMAND_TIMEOUT_MS }));
  harness.onCleanup("WebKit browser", async () => {
    await withTimeout("WebKit close", COMMAND_TIMEOUT_MS, () => browser.close());
  });
  // Playwright's page timeouts do not cover evaluate or raw input.
  const bounded = (operation, fn) => withTimeout(`WebKit ${operation}`, COMMAND_TIMEOUT_MS, fn);
  const page = await bounded("newPage", () => browser.newPage({ viewport: VIEWPORT }));
  await bounded("addInitScript", () => page.addInitScript(OBSERVE_NBAX));
  page.on("pageerror", (error) => console.error("[webkit] page error:", error));
  // Playwright WebKit has no IME composition command. Deliver composition
  // events to the focused textarea used by the real host fallback.
  function composition(types, text) {
    return bounded(types.join("/"), () => page.evaluate(({ types, text }) => {
      const target = document.activeElement;
      if (!target?.matches("textarea[data-nb-ime]")) throw new Error("Expected the focused IME textarea");
      for (const type of types) {
        target.dispatchEvent(new CompositionEvent(type, { data: text, bubbles: true }));
      }
    }, { types, text }));
  }
  return await exercise({
    ev: (expression) => bounded("evaluate", () => page.evaluate(expression)),
    navigate: (url) => bounded("goto", () => page.goto(url, { waitUntil: "commit" })),
    click: (x, y) => bounded("mouse.click", () => page.mouse.click(x, y)),
    async wheel(x, y) {
      await bounded("mouse.move", () => page.mouse.move(x, y));
      await bounded("mouse.wheel", () => page.mouse.wheel(0, 120));
    },
    type: (text) => bounded("keyboard.type", () => page.keyboard.type(text)),
    key: (key, _code, _virtualKey, modifier) => bounded(
      "keyboard.press",
      () => page.keyboard.press((modifier ? modifier + "+" : "") + key),
    ),
    mark: (text) => composition(["compositionstart", "compositionupdate"], text),
    commit: (text) => composition(["compositionend"], text),
  });
}

export async function verifyWeb(tmp, h, browser) {
  return await withHarness(`b3-web-${browser}`, async (harness) => {
    const env = await h.stack(harness, tmp, browser);
    const web = harness.spawn(
      "serve_web",
      process.execPath,
      [join(h.TSX, "serve_web.mjs"), "--upstream", `127.0.0.1:${env.proxy.port}`,
        "--listen", "0", "--wasm", h.WEB_WASM, "--server-bin", h.SERVER_BIN, "--db", env.db],
      {
        env: { ...process.env, TASKDESK_TOKEN: h.TOKEN },
        stdio: ["ignore", "pipe", "inherit"],
      },
    );
    const match = await web.waitForOutput("serve_web startup", /listening on (http:\S+)/, 20_000, { stream: "out" });
    const url = match[1];
    const exercise = (page) => scenarios(page, url, env, tmp, h, browser);
    return await (browser === "chrome" ? withChrome(h.TSX, exercise) : withWebKit(harness, exercise));
  });
}

async function scenarios(page, url, env, tmp, h, browser) {
  const { ev } = page;
  async function wait(label, expression, timeout = 15_000) {
    return await waitUntil(
      `web wait: ${label}`,
      timeout,
      () => ev(expression),
      {
        intervalMs: 20,
        onTimeout: async () => JSON.stringify(await ev("globalThis.__taskdesk?.state()")),
      },
    );
  }
  const state = () => ev("__taskdesk.state()");
  const status = () => ev("__taskdesk.formStatus()");
  const field = (pointer) => ev(`__taskdesk.wasm.td_field(${JSON.stringify(pointer)})`);
  const frames = (n = 1) => ev(`(async () => { for (let i = 0; i < ${n}; i++) await __b3.frame(); return true; })()`);
  async function mouse(x, y) {
    await page.click(x, y);
    await frames(2);
  }
  // Waits for the target to be published: a status effect shows its buttons
  // a few frames after the status changes.
  async function click(selector) {
    const at = await wait(selector, `(() => { const el = ${selector}; return el ? __b3.centre(el) : null; })()`, 5_000);
    await mouse(at.x, at.y);
  }
  // Plain keystrokes (a secret field takes keys, not IME text).
  async function typeKeys(text) {
    await page.type(text);
    await frames(2);
  }
  const press = (label) => click(`__b3.button(${JSON.stringify(label)})`);
  const axSet = async (selector, text) => {
    await ev(`(() => { __b3.setValue(${selector}, ${JSON.stringify(text)}); return true; })()`);
    await frames(2);
  };
  async function select(prefix) {
    await click(`__b3.option(${JSON.stringify(prefix)})`);
    const id = await wait(`the row ${prefix}`, `(() => { const s = __taskdesk.state(); const row = s.rows.find((r) => r.title.startsWith(${JSON.stringify(prefix)})); return row && s.form.task === row.id ? row.id : null; })()`);
    return id;
  }
  const rowById = async (id) => (await state()).rows.find((row) => row.id === id);
  async function hidden(secret) {
    const probe = await ev(`(() => {
      const s = ${JSON.stringify(secret)};
      const ime = [...document.querySelectorAll("textarea, input, [contenteditable]")].map((el) => el.value ?? el.textContent).join("|");
      return {
        state: __taskdesk.wasm.td_state().includes(s),
        dom: document.documentElement.outerHTML.includes(s),
        mirror: document.querySelector("#mirror").textContent.includes(s),
        inputs: ime.includes(s),
        storage: JSON.stringify({ ...localStorage, ...sessionStorage }).includes(s),
      };
    })()`);
    if (Object.values(probe).some(Boolean)) throw new Error(`web: the audit note leaked: ${JSON.stringify(probe)}`);
    return probe;
  }
  const mcp = [];
  async function externalWrite(id, title) {
    const started = Date.now();
    const written = await env.stdio.rename(env.db, id, title, `b3-web-mcp-${mcp.length}`);
    const written_at = Date.now();
    await wait("the MCP write in the list", `__taskdesk.state().rows.some((r) => r.id === ${JSON.stringify(id)} && r.title === ${JSON.stringify(title)})`, 10_000);
    const entry = { task: id, title, revision: written.revision, seenMs: Date.now() - written_at, roundTripMs: Date.now() - started };
    mcp.push(entry);
    return entry;
  }

  if ((await env.proxy.admin("POST", "/__hold_list")).status !== 200) {
    throw new Error("web C0: could not hold the first list request");
  }
  await page.navigate(url);
  await wait("the page", `document.documentElement.dataset.ready === "1"`, 30_000);
  await ev(HELPERS);
  await wait("the live link with a list request in flight", `__taskdesk.state().link === "live" &&
    __taskdesk.wasm.td_l_request_count() === 1`);
  // The Wasm queue can be visible before the request reaches the proxy.
  const listDeadline = AbortSignal.timeout(5_000);
  let proxyState = null;
  try {
    do {
      proxyState = await env.proxy.state(listDeadline);
      if (proxyState.list_held) break;
      await delay(20, undefined, { signal: listDeadline });
    } while (!listDeadline.aborted);
  } catch (error) {
    if (!listDeadline.aborted) throw error;
  }
  if (!proxyState?.list_held) {
    throw new Error(`web C0: the list request did not reach the proxy within 5 s (last proxy state: ${JSON.stringify(proxyState)})`);
  }
  await frames(2);
  const held = await ev(`(async () => {
    const before = __taskdesk.rafCount;
    await new Promise(resolve => setTimeout(resolve, 300));
    return { raf_delta: __taskdesk.rafCount - before, busy: __taskdesk.wasm.td_busy(),
      pending: __taskdesk.wasm.td_l_request_count() };
  })()`);
  if (held.raf_delta !== 0 || held.busy !== 0 || held.pending !== 1 ||
      !(await env.proxy.state()).list_held) {
    throw new Error(`web C0: list read on the wire ${JSON.stringify(held)}`);
  }
  // Arm the observation before releasing the reply. The AX label is published
  // with the accepted frame, after the failure status reaches the footer.
  // Starting in the page avoids a CDP round trip consuming the retry window.
  await ev(`(() => {
    const duration = 100;
    globalThis.__b3Backoff = new Promise(resolve => {
      const observer = new MutationObserver(() => {
        if (!__b3.byLabel("Read tasks_list failed")) return;
        observer.disconnect();
        clearTimeout(timeout);
        const { wasm } = __taskdesk;
        wasm.td_now(performance.now());
        const due = wasm.td_next_wakeup_ms();
        const before = __taskdesk.rafCount;
        setTimeout(() => resolve({
          due, raf_delta: __taskdesk.rafCount - before,
          pending: wasm.td_l_request_count(), loads: __taskdesk.state().loads,
        }), duration);
      });
      const timeout = setTimeout(() => {
        observer.disconnect();
        resolve({ error: "failure footer never reached the AX mirror" });
      }, 15_000);
      observer.observe(document.querySelector("#mirror"), {
        childList: true, subtree: true, attributes: true, attributeFilter: ["aria-label"],
      });
    });
    return true;
  })()`);
  if ((await env.proxy.admin("POST", "/__fail_list")).status !== 200) {
    throw new Error("web C0: could not release the held list request");
  }
  const backoff = await ev("globalThis.__b3Backoff");
  if (backoff.error || backoff.due <= 100 || backoff.raf_delta !== 0 || backoff.pending !== 0 || backoff.loads !== 0) {
    throw new Error(`web C0: list retry backoff ${JSON.stringify(backoff)}`);
  }
  await wait("the live list after the timer retry", `(() => { const s = __taskdesk.state(); return s.link === "live" && s.rows.length >= 6 && __b3.options().length === s.rows.length; })()`);
  const nonce = String(Date.now() % 1_000_000);
  const seen = {};
  seen.B3_C0_LIST_WAIT = { wire_raf_delta: held.raf_delta, backoff_raf_delta: backoff.raf_delta, retry_loaded: true };
  console.log(`[${browser}] B3_C0_LIST_WAIT ${JSON.stringify(seen.B3_C0_LIST_WAIT)}`);
  const ready = await state();
  async function assertNoVisibleErrors() {
    await wait("the error rows to be hidden", `!__b3.nodes().some(node => {
      const label = node.getAttribute("aria-label") ?? "";
      return (/still needs review and cannot be marked done\\.|^Clear Needs review before marking this task Done\\.$|^Use 3 to 120 characters\\.$/.test(label)
        || node.hasAttribute("aria-errormessage")) && __b3.rect(node).h > 0;
    })`, 5_000);
  }
  await assertNoVisibleErrors();
  seen.B3_READY = { rows: ready.rows.length, list_h: ready.list_h, nonce };
  console.log(`[${browser}] B3_READY ${JSON.stringify(seen.B3_READY)}`);

  const idle = `__taskdesk.wasm.td_busy() === 0 && __taskdesk.state().link === "live" &&
    !document.activeElement?.matches("input, textarea, [contenteditable]")`;
  await wait("the idle page", idle);
  // Let any already scheduled frame drain before observing the idle window.
  await sleep(50);
  seen.B3_C0_IDLE = await ev(`(async () => {
    const idleBefore = ${idle};
    const before = __taskdesk.rafCount;
    await new Promise((resolve) => setTimeout(resolve, 300));
    return { idle_before: idleBefore, idle_after: ${idle}, raf_delta: __taskdesk.rafCount - before };
  })()`);
  console.log(`[${browser}] B3_C0_IDLE ${JSON.stringify(seen.B3_C0_IDLE)}`);
  if (!seen.B3_C0_IDLE.idle_before || !seen.B3_C0_IDLE.idle_after || seen.B3_C0_IDLE.raf_delta !== 0) {
    throw new Error(`web C0 idle: ${JSON.stringify(seen.B3_C0_IDLE)}`);
  }

  // (1) 100,000 rows, 240 wheel frames with no app JS, one row click.
  await press("100k stress");
  await wait("100,000 synthetic rows", `__b3.options()[0]?.getAttribute("aria-setsize") === "100000"`);
  await frames(4);
  const list = await ev(`__b3.centre(__b3.list())`);
  const before = await ev(`({ entries: __taskdesk.appJsCalls, frames: __taskdesk.stat(0), statEntries: __taskdesk.stat(5) })`);
  for (let i = 0; i < 240; i++) {
    await page.wheel(list.x, list.y);
    await frames(1);
  }
  await frames(2);
  const after = await ev(`({ entries: __taskdesk.appJsCalls, frames: __taskdesk.stat(0) })`);
  await frames(1);
  const statEntries = await ev(`__taskdesk.stat(5)`);
  if (statEntries !== before.statEntries) {
    throw new Error(`web S1: stat(5) changed during scroll: ${before.statEntries} -> ${statEntries}`);
  }
  const target = await ev(`(() => {
    const box = __b3.rect(__b3.list());
    const row = __b3.options().find((el) => { const r = __b3.rect(el); return r.y >= box.y + 44 && r.y + r.h <= box.y + box.h - 44; });
    return { key: "syn-" + (Number(row.getAttribute("aria-posinset")) - 1), at: __b3.centre(row) };
  })()`);
  const clickBefore = await ev(`({ entries: __taskdesk.appJsCalls, logged: __taskdesk.dispatches().length })`);
  await mouse(target.at.x, target.at.y);
  const clicked = await ev(`({ log: __taskdesk.dispatches(), entries: __taskdesk.appJsCalls, selected: __taskdesk.wasm.td_selected_key() })`);
  const fresh = clicked.log.slice(clickBefore.logged);
  if (fresh.length !== 1) throw new Error(`web S1: the row click dispatched ${fresh.length} times: ${JSON.stringify(fresh)}`);
  seen.B3_S1 = {
    frames: after.frames - before.frames,
    scroll_js_entries: after.entries - before.entries,
    click_action: fresh[0][0],
    click_key: fresh[0][1],
    expected_key: target.key,
    selected_key: clicked.selected,
    click_js_entries: clicked.entries - clickBefore.entries,
  };
  console.log(`[${browser}] B3_S1 ${JSON.stringify(seen.B3_S1)}`);
  if (seen.B3_S1.selected_key !== seen.B3_S1.click_key) throw new Error("web S1: the list selected another row");
  await press("Live tasks");
  await wait("the live rows", `(() => { const s = __taskdesk.state(); return !s.stress && __b3.options().length === s.rows.length && __b3.options()[0]?.getAttribute("aria-setsize") === String(s.rows.length); })()`);

  async function clickStressRow(skipKey = null) {
    if (skipKey === null) await press("100k stress");
    await wait("the synthetic rows", `__b3.options()[0]?.getAttribute("aria-setsize") === "100000"`);
    const target = await ev(`(() => {
      const box = __b3.rect(__b3.list());
      const row = __b3.options().find((el) => {
        const r = __b3.rect(el);
        const key = "syn-" + (Number(el.getAttribute("aria-posinset")) - 1);
        return key !== ${JSON.stringify(skipKey)} && r.y >= box.y + 44 && r.y + r.h <= box.y + box.h - 44;
      });
      return { key: "syn-" + (Number(row.getAttribute("aria-posinset")) - 1), at: __b3.centre(row) };
    })()`);
    const logged = await ev("__taskdesk.dispatches().length");
    await mouse(target.at.x, target.at.y);
    const dispatch = (await ev("__taskdesk.dispatches()"))[logged];
    if (dispatch?.[0] !== "select_task" || dispatch[1] !== target.key) {
      throw new Error(`web C0: click on ${target.key} dispatched ${JSON.stringify(dispatch)}`);
    }
    return target.key;
  }
  async function leaveStress() {
    await press("Live tasks");
    await wait("the restored live rows", `(() => {
      const s = __taskdesk.state();
      return !s.stress && __b3.options()[0]?.getAttribute("aria-setsize") === String(s.rows.length);
    })()`);
  }
  const clean = await select("B3 IME target");
  if ((await status()).dirty) throw new Error("web C0: expected a clean draft");
  const cleanKey = await clickStressRow();
  const pane = `${cleanKey} · no task to edit`;
  await wait("the empty form on the synthetic row", `(() => {
    const s = __taskdesk.state();
    return s.selected === ${JSON.stringify(cleanKey)} && s.form.task === "" && Boolean(__b3.byLabel(${JSON.stringify(pane)}));
  })()`);
  await click(`__b3.fieldAfter("Title")`);
  await typeKeys("empty");
  await click(`__b3.fieldAfter("Needs review")`);
  await click(`__b3.fieldAfter("Audit note")`);
  await typeKeys("private");
  const empty = await ev(`({
    status: __taskdesk.formStatus(), title: __b3.fieldAfter("Title").textContent,
    checked: __b3.fieldAfter("Needs review").getAttribute("aria-checked"),
    secretWidget: __b3.fieldAfter("Audit note").textContent
  })`);
  if (empty.status.dirty || empty.status.secret_has_value || empty.status.has_conflict ||
      empty.title !== "" || empty.checked !== "false" || empty.secretWidget !== "") {
    throw new Error(`web C0: an empty form kept an edit or failed to restore a widget ${JSON.stringify(empty)}`);
  }
  const nextKey = await clickStressRow(cleanKey);
  await wait("the next synthetic row after edits to an empty form", `(() => {
    const s = __taskdesk.state();
    return s.selected === ${JSON.stringify(nextKey)} && s.form.task === "";
  })()`);
  seen.B3_C0_EMPTY_EDITS = { from: cleanKey, to: nextKey, clean: true };
  console.log(`[${browser}] B3_C0_EMPTY_EDITS ${JSON.stringify(seen.B3_C0_EMPTY_EDITS)}`);

  await wait("no pending network work before Save Task", `__taskdesk.wasm.td_busy() === 0`);
  const forwarded = (await env.proxy.state()).forwarded;
  await press("Save Task");
  await sleep(300);
  const forwardedDelta = (await env.proxy.state()).forwarded - forwarded;
  if (forwardedDelta !== 0 || (await status()).task !== "") {
    throw new Error(`web C0: Save Task on ${nextKey} forwarded ${forwardedDelta} requests or retargeted the form from ${clean}`);
  }
  await leaveStress();

  const dirtyTask = await select("B3 Review target");
  const draft = "C0 unsaved title";
  await axSet(`__b3.fieldAfter("Title")`, draft);
  await wait("the dirty title draft", `__taskdesk.formStatus().dirty && __taskdesk.wasm.td_field("/title") === ${JSON.stringify(draft)}`);
  const refusedKey = await clickStressRow();
  const refused = await state();
  if (refused.selected !== dirtyTask || refused.form.task !== dirtyTask || !refused.form.dirty ||
      refused.form.title !== draft || !await ev(`Boolean(__b3.byLabel(${JSON.stringify(dirtyTask)}))`)) {
    throw new Error(`web C0: click on ${refusedKey} did not keep the selected task and draft`);
  }
  // Save on a form with no task must leave dispatch error-free.
  const dispatchError = await ev(`__taskdesk.stat(8)`);
  if (dispatchError !== 0) throw new Error(`web C0: a dispatch failed (${dispatchError})`);
  seen.B3_C0_STRESS = { clean_key: cleanKey, pane, forwarded_delta: forwardedDelta, refused_key: refusedKey, draft_kept: true, dispatch_error: dispatchError };
  console.log(`[${browser}] B3_C0_STRESS ${JSON.stringify(seen.B3_C0_STRESS)}`);
  await leaveStress();

  // (2) Chinese IME composition held across an external MCP write.
  const imeTask = await select("B3 IME target");
  // A committed edit first, so the draft the remote write meets is dirty.
  await axSet(`__b3.fieldAfter("Priority")`, "4");
  await wait("the priority edit", `__taskdesk.formStatus().dirty && __taskdesk.wasm.td_field("/priority") === "4"`, 5_000);
  await click(`__b3.fieldAfter("Title")`);
  const marked = "ren wu";
  await page.mark(marked);
  await frames(2);
  const composing = await wait("the composition", `__b3.fieldAfter("Title").textContent.includes(${JSON.stringify(marked)}) && __b3.fieldAfter("Title").textContent`, 5_000);
  const dirtyBefore = (await status()).dirty;
  const remote = `MCP 远程改名 ${nonce}`;
  const sync = await externalWrite(imeTask, remote);
  await frames(2);
  const markedAfter = await ev(`__b3.fieldAfter("Title").textContent`);
  const discards = await ev(`__taskdesk.stat(2)`);
  const draftTitle = await field("/title");
  const draftPriority = await field("/priority");
  const kept = markedAfter === composing;
  if (!kept || discards !== 0 || draftTitle !== "B3 IME target" || draftPriority !== "4" || !dirtyBefore || !(await status()).dirty) {
    throw new Error(`web S2: kept=${kept} (${composing} -> ${markedAfter}) discards=${discards} title=${draftTitle} priority=${draftPriority} dirty_before=${dirtyBefore}`);
  }
  await page.commit("任务");
  await frames(2);
  await wait("the committed text", `__taskdesk.formStatus().dirty && __taskdesk.wasm.td_field("/title").includes("任务")`, 5_000);
  seen.B3_S2 = {
    task: imeTask,
    sync_ms: sync.seenMs,
    discard_ime: discards,
    marked_kept: kept,
    marked_text: markedAfter,
    draft_title_during_sync: draftTitle,
    dirty_before_sync: dirtyBefore,
    draft_priority_after_sync: draftPriority,
    committed_title: await field("/title"),
    remote_title: remote,
  };
  console.log(`[${browser}] B3_S2 ${JSON.stringify(seen.B3_S2)}`);

  // (4a) 409: Keep my draft (the audit note survives), then Reload.
  const conflictSecret = `audit-conflict-${nonce}`;
  await click(`__b3.fieldAfter("Audit note")`);
  await typeKeys(conflictSecret);
  await frames(2);
  await wait("the audit note", `__taskdesk.formStatus().secret_has_value`, 5_000);
  const hiddenKeep = await hidden(conflictSecret);
  const mine = await field("/title");
  await press("Save Task");
  await wait("the 409", `__taskdesk.formStatus().has_conflict`);
  if (!(await status()).secret_has_value) throw new Error("web: the conflict dropped the audit note");
  await press("Rebase & Keep Mine");
  await wait("the rebase", `(() => { const s = __taskdesk.formStatus(); return !s.has_conflict && !s.in_flight; })()`);
  const keptSecret = (await status()).secret_has_value;
  if (!keptSecret) throw new Error("web: KeepLocalDraft dropped the audit note");
  await press("Save Task");
  await wait("the rebased save", `(() => { const s = __taskdesk.formStatus(); const row = __taskdesk.state().rows.find((r) => r.id === ${JSON.stringify(imeTask)}); return row && row.title === ${JSON.stringify(mine)} && !s.dirty && !s.in_flight; })()`);
  seen.B3_409_KEEP = {
    task: imeTask,
    title: mine,
    revision: (await rowById(imeTask)).revision,
    secret_kept_through_conflict: keptSecret,
    secret_hidden: hiddenKeep,
  };
  console.log(`[${browser}] B3_409_KEEP ${JSON.stringify(seen.B3_409_KEEP)}`);
  // The local edit comes first: an untouched form follows the MCP write
  // instead of conflicting with it.
  const reloadSource = `MCP reload source ${nonce}`;
  await axSet(`__b3.fieldAfter("Title")`, "本地修改 local edit");
  await wait("the local edit", `__taskdesk.formStatus().dirty`, 5_000);
  await externalWrite(imeTask, reloadSource);
  if (await field("/title") !== "本地修改 local edit") throw new Error("web: the MCP write overwrote the dirty draft");
  await press("Save Task");
  await wait("the second 409", `__taskdesk.formStatus().has_conflict`);
  if ((await env.proxy.admin("POST", "/__fail_task")).status !== 200) throw new Error("task read fault did not arm");
  await press("Reload Server");
  await press("Retry Refresh");
  await wait("the retry snapshot", `__taskdesk.formStatus().has_conflict && !__taskdesk.formStatus().in_flight && Boolean(__b3.button("Reload Server"))`);
  if (await field("/title") !== "本地修改 local edit") throw new Error("retry replaced the local draft");
  await press("Reload Server");
  await wait("the reload", `(() => { const s = __taskdesk.formStatus(); return !s.has_conflict && !s.dirty && __taskdesk.wasm.td_field("/title") === ${JSON.stringify(reloadSource)}; })()`);
  await wait("the title widget", `__b3.fieldAfter("Title").textContent === ${JSON.stringify(reloadSource)}`, 5_000);
  seen.B3_409_RELOAD = { task: imeTask, title: await field("/title"), base_revision: await field("/expected_revision") };
  console.log(`[${browser}] B3_409_RELOAD ${JSON.stringify(seen.B3_409_RELOAD)}`);

  seen.B3_S6 = await verifyFocusKeymap(page, { wait, click, select, axSet, frames, status, nonce });
  console.log(`[${browser}] B3_S6 ${JSON.stringify(seen.B3_S6)}`);

  async function assertInlineError(message, fieldLabel) {
    const layout = await wait("visible inline error and its ARIA relation", `(() => {
      const owner = __b3.fieldAfter(${JSON.stringify(fieldLabel)});
      if (owner?.getAttribute("aria-invalid") !== "true") return null;
      const error = (owner.getAttribute("aria-errormessage") ?? "").split(/\\s+/)
        .map(id => document.getElementById(id))
        .find(node => node?.textContent === ${JSON.stringify(message)});
      if (!error) return null;
      const { status_line, banner } = __taskdesk.state();
      const footer = __b3.byLabel(status_line), feed = __b3.byLabel(banner);
      if (!footer || !feed) return null;
      const { width, height } = document.querySelector("#surface").getBoundingClientRect();
      return { error: __b3.rect(error), owner: __b3.rect(owner),
        bars: [__b3.rect(footer), __b3.rect(feed)], width, height };
    })()`, 5_000);
    const { error, owner, bars, width, height } = layout;
    if (!(error.w > 0 && error.h > 0 && error.x >= 0 && error.y >= 0 &&
        error.x + error.w <= width && error.y + error.h <= height &&
        owner.y + owner.h <= error.y &&
        bars.every(bar => error.y + error.h <= bar.y))) {
      throw new Error(`Inline error outside its field or overlapping the status bars: ${JSON.stringify(layout)}`);
    }
  }

  // (3) Cross-field 422: the check box, and only it, is aria-invalid.
  const reviewTask = await select("B3 Review target");
  await wait("the review target's needs_review=true", `__taskdesk.wasm.td_field("/needs_review") === "true"`, 5_000);
  await wait("the check box to show needs_review", `__b3.fieldAfter("Needs review").getAttribute("aria-checked") === "true"`, 5_000);
  await axSet(`__b3.fieldAfter("Status")`, "done");
  await wait("status=done", `__taskdesk.wasm.td_field("/status") === "done"`, 5_000);
  await press("Save Task");
  await wait("the 422", `__taskdesk.formStatus().field_errors.some((e) => e.startsWith("/needs_review "))`);
  const invalid = await wait("aria-invalid in the mirror", `(() => {
    const marked = [...document.querySelectorAll('#mirror [aria-invalid="true"]')];
    return marked.length ? marked.map((el) => ({ role: el.getAttribute("role"), id: el.dataset.nbId, error: el.getAttribute("aria-errormessage") })) : null;
  })()`, 5_000);
  if (invalid.length !== 1 || invalid[0].role !== "checkbox") throw new Error(`web S3: ${JSON.stringify(invalid)}`);
  seen.B3_S3 = {
    task: reviewTask,
    field_errors: (await status()).field_errors,
    aria_invalid: `${invalid.length} node (role=${invalid[0].role})`,
  };
  console.log(`[${browser}] B3_S3 ${JSON.stringify(seen.B3_S3)}`);
  await assertInlineError("Clear Needs review before marking this task Done.", "Needs review");
  await click(`__b3.fieldAfter("Needs review")`);
  await assertNoVisibleErrors();
  await press("+ New Task");
  await axSet(`__b3.fieldAfter("Title (3–120 characters)")`, "ab");
  await press("Create Task (POST)");
  await assertInlineError("Use 3 to 120 characters.", "Title (3–120 characters)");
  await axSet(`__b3.fieldAfter("Title (3–120 characters)")`, "Valid title");
  await assertNoVisibleErrors();
  await press("Back to Edit");
  console.log(`[${browser}] B3_INLINE_VALIDATION {"review_and_title_fit":true}`);

  // (4b) A committed write whose reply is lost, SIGKILL, restart, replay.
  const dropTask = await select("B3 Drop target");
  const dropTitle = `丢响应重放 Replay ${nonce}`;
  await axSet(`__b3.fieldAfter("Title")`, dropTitle);
  const dropSecret = `audit-drop-${nonce}`;
  await click(`__b3.fieldAfter("Audit note")`);
  await typeKeys(dropSecret);
  await frames(2);
  await wait("the drop draft", `(() => { const s = __taskdesk.formStatus(); return s.dirty && s.secret_has_value; })()`, 5_000);
  const armed = await env.proxy.admin("POST", "/__drop_next");
  if (armed.status !== 200) throw new Error(`web: the drop proxy refused to arm (${armed.status})`);
  await press("Save Task");
  await wait("the frozen write", `__taskdesk.state().form.has_frozen`, 30_000);
  const hiddenDrop = await hidden(dropSecret);
  // The frozen write pins the form to its task: picking another row is
  // refused, and the pane keeps naming the task a replay would write.
  const pinnedBefore = await ev(`__taskdesk.appJsCalls`);
  const otherRow = (await state()).rows.find((r) => r.id !== dropTask);
  await click(`__b3.option(${JSON.stringify(otherRow.title)})`);
  await frames(4);
  const pinned = await ev(`(() => {
    const s = __taskdesk.state();
    const other = ${JSON.stringify(otherRow.id)};
    const labels = __b3.nodes().map((el) => el.getAttribute("aria-label"));
    const calls = __taskdesk.appJsCalls - ${pinnedBefore};
    return {
      task: ${JSON.stringify(dropTask)},
      clicked: other,
      dispatched: calls > 0 ? __taskdesk.dispatches().slice(-calls) : [],
      selected: __taskdesk.wasm.td_selected_key(),
      host_selected: s.selected,
      form_task: s.form.task,
      pane_names_task: labels.includes(${JSON.stringify(dropTask)}),
      pane_names_clicked: labels.includes(other),
    };
  })()`);
  if (
    !pinned.dispatched.some(([action, key]) => action === "select_task" && key === pinned.clicked) ||
    pinned.selected !== dropTask || pinned.host_selected !== dropTask || pinned.form_task !== dropTask ||
    !pinned.pane_names_task || pinned.pane_names_clicked
  ) {
    throw new Error(`web: a frozen write let the selection move: ${JSON.stringify(pinned)}`);
  }
  seen.B3_S4_PINNED = pinned;
  console.log(`[${browser}] B3_S4_PINNED ${JSON.stringify(pinned)}`);
  const lost = h.lostWriteFacts(env.db, dropTask);
  lost.proxy = await env.proxy.state();
  seen.B3_AWAIT_RESTART = { task: dropTask, frozen_key_masked: (await status()).frozen_key, secret_hidden: hiddenDrop };
  console.log(`[${browser}] B3_AWAIT_RESTART ${JSON.stringify(seen.B3_AWAIT_RESTART)}`);
  await h.restartBehindProxy(env, tmp, browser);
  await wait("the change stream to come back", `__taskdesk.state().link === "live"`, 60_000);
  await press("Replay Same Key");
  await wait("the replay", `(() => { const s = __taskdesk.formStatus(); return !__taskdesk.state().form.has_frozen && !s.in_flight && !s.dirty; })()`, 30_000);
  await wait("the replayed title", `__taskdesk.state().rows.some((r) => r.id === ${JSON.stringify(dropTask)} && r.title === ${JSON.stringify(dropTitle)})`);
  seen.B3_S4_REPLAYED = {
    task: dropTask,
    title: dropTitle,
    revision_after: (await rowById(dropTask)).revision,
    secret_has_value: (await status()).secret_has_value,
  };
  console.log(`[${browser}] B3_S4_REPLAYED ${JSON.stringify(seen.B3_S4_REPLAYED)}`);

  const collisionDraft = "DT2 colliding draft";
  await axSet(`__b3.fieldAfter("Title")`, collisionDraft);
  if ((await env.proxy.admin("POST", "/__collide")).status !== 200) throw new Error("key collision did not arm");
  await press("Save Task");
  await wait("key collision", `__taskdesk.state().form.has_frozen && Boolean(__b3.byLabel("Key collision."))`);
  if (await ev(`Boolean(__b3.button("Replay Same Key"))`)) throw new Error("key collision offered a replay");
  await press("Abandon");
  await wait("abandoned collision", `!__taskdesk.state().form.has_frozen`);
  if (await field("/title") !== collisionDraft) throw new Error("abandoning the collision dropped the draft");
  await press("Discard Draft");
  await wait("discarded draft", `!__taskdesk.formStatus().dirty && __taskdesk.wasm.td_field("/title") === ${JSON.stringify(dropTitle)}`);
  await press("Receipts");
  await wait("receipt drawer", `[...document.querySelectorAll("#mirror [aria-label]")].some(node => /^#.*tasks_update/.test(node.getAttribute("aria-label")))`);
  await press("Receipts");
  seen.B3_DT2 = { collision_discard_receipts: true };
  console.log(`[${browser}] B3_DT2 ${JSON.stringify(seen.B3_DT2)}`);

  const createdAudit = `audit-create-${nonce}`;
  seen.B3_DT1 = await verifyListShell(page, { wait, press, click, typeKeys, axSet, state, createdAudit, nonce });
  console.log(`[${browser}] B3_DT1 ${JSON.stringify(seen.B3_DT1)}`);

  // (5) The 16 ms / 32 MiB limits belong to QuickJS (macOS). The browser's
  // half: 1,000 instances of the same module and bundle, each mounted,
  // stepped and disposed, leave no live handle or scene node behind.
  await ev(LIFECYCLE_SETUP);
  for (let from = 0; from < LIFECYCLE_COUNT; from += LIFECYCLE_BATCH) {
    await ev(lifecycleRounds(from, Math.min(from + LIFECYCLE_BATCH, LIFECYCLE_COUNT)));
  }
  seen.B3_S5 = await ev(LIFECYCLE_RESULT);
  console.log(`[${browser}] B3_S5 ${JSON.stringify(seen.B3_S5)}`);
  if (seen.B3_S5.rounds !== LIFECYCLE_COUNT || seen.B3_S5.peak.handles === 0) {
    throw new Error(`web S5: ${JSON.stringify(seen.B3_S5)}`);
  }

  // Leaks: nowhere in the page, nowhere on disk.
  for (const secret of [conflictSecret, dropSecret, createdAudit]) await hidden(secret);
  h.assertNoPlaintext(env.db, [conflictSecret, dropSecret, createdAudit]);
  const afterFacts = h.lostWriteFacts(env.db, dropTask);
  const report = h.summarize(browser, seen, mcp, lost, afterFacts, env);
  if (mcp[0].seenMs >= BUDGET_MS) throw new Error(`web S2: SSE took ${mcp[0].seenMs} ms`);
  return report;
}

async function verifyListShell(page, { wait, press, click, typeKeys, axSet, state, createdAudit, nonce }) {
  const { ev } = page;
  const title = `DT1 Created ${nonce}`;
  await press("+ New Task");
  await axSet('__b3.fieldAfter("Title (3–120 characters)")', title);
  await axSet('__b3.fieldAfter("Initial status")', "blocked");
  await axSet('__b3.fieldAfter("Priority (1 highest, 5 lowest)")', "2");
  await click('__b3.fieldAfter("Audit note (write-only)")');
  await typeKeys(createdAudit);
  await press("Create Task (POST)");
  const created = await wait("the created task and its selection", `(() => {
    const s = __taskdesk.state();
    return !s.creating && s.rows.find(r => r.title === ${JSON.stringify(title)} &&
      r.status === "blocked" && r.id === s.selected);
  })()`);
  await axSet('__b3.fieldAfter("Search title or ID")', created.id.toUpperCase());
  const options = n => `__b3.options().length === ${n}`;
  await wait("search by ID", options(1));
  await press("Open");
  await wait("search combined with Open", options(0));
  await press("Blocked");
  await wait("search combined with Blocked", options(1));

  const pixel = `(() => {
    const canvas = document.querySelector("#surface");
    return JSON.stringify([...canvas.getContext("2d").getImageData(canvas.width - 20, 10, 1, 1).data]);
  })()`;
  const light = await ev(pixel);
  await press("Dark");
  await wait("the dark palette on the surface", `__taskdesk.state().dark && ${pixel} !== ${JSON.stringify(light)}`);
  await press("Light");
  await wait("the light palette restored", `!__taskdesk.state().dark && ${pixel} === ${JSON.stringify(light)}`);
  const layout = `(() => {
    const commands = __b3.rect(__b3.button("Commands"));
    const status = __taskdesk.state().status_line;
    const footerNode = __b3.byLabel(status);
    if (!footerNode) throw new Error("Status line is missing from the AX mirror: " + status);
    const footer = __b3.rect(footerNode);
    const { width, height } = document.querySelector("#surface").getBoundingClientRect();
    const inside = r => r.w > 0 && r.h > 0 && r.x >= 0 && r.y >= 0 &&
      r.x + r.w <= width && r.y + r.h <= height;
    return { commands, footer, width, height,
      fits: inside(commands) && inside(footer) && commands.y + commands.h <= footer.y };
  })()`;
  async function checkLayout() {
    const measured = await ev(layout);
    if (!measured.fits) throw new Error(`Commands and footer layout: ${JSON.stringify(measured)}`);
  }
  await checkLayout();
  const height = (await state()).list_height;
  await ev('document.querySelector("#surface").style.height = "480px"');
  await wait("shorter list after viewport resize", `__taskdesk.state().list_height < ${height}`);
  await wait("the resized list layout to reach accessibility", `${layout}.fits`);
  await checkLayout();
  await ev('document.querySelector("#surface").style.removeProperty("height")');
  await wait("default viewport restored", `__taskdesk.state().list_height === ${height}`);

  await press("Delete Task");
  if ((await state()).confirming_delete !== created.id) throw new Error("delete did not ask for confirmation");
  await press("Cancel");
  if (!(await state()).rows.some(row => row.id === created.id)) throw new Error("cancel removed the task");
  await press("Delete Task");
  await press("Confirm Delete");
  await wait("the deleted task to leave the list", `(() => {
    const s = __taskdesk.state();
    return !s.selected && !s.rows.some(row => row.id === ${JSON.stringify(created.id)});
  })()`);
  const loads = (await state()).loads;
  await press("Refresh");
  await wait("manual refresh", `__taskdesk.state().loads > ${loads}`);
  return { task: created.id, search_filter_theme_delete_resize_refresh: true };
}

async function verifyFocusKeymap(page, { wait, click, select, axSet, frames, status, nonce }) {
  const { ev } = page;
  await ev(`(async () => {
    const { readMirrorTree } = await import("/platform/web/js/nb_aria_mirror.mjs");
    globalThis.__b3FocusTree = () => readMirrorTree(document.querySelector("#mirror"));
    return true;
  })()`);
  const snapshot = () => ev(`(() => {
    const tree = __b3FocusTree();
    return {
      focused: tree.focused,
      label: tree.nodes.find(n => n.id === tree.focused)?.label,
      title: __b3.fieldAfter("Title")?.dataset.nbId,
      query: __b3.fieldAfter("Command input")?.dataset.nbId,
      pane: Boolean(__b3.byLabel("Command palette")),
      text: __b3.fieldAfter("Command input")?.textContent,
    };
  })()`);
  const mod = await ev(`/Mac|iPhone|iPad|iPod/i.test(navigator.userAgentData?.platform || navigator.platform) ? "Meta" : "Control"`);
  const entries = () => ev("__taskdesk.appJsCalls");
  const lifecycle = () => ev("__taskdesk.stat(10)");
  const keys = {
    k: ["KeyK", 75], s: ["KeyS", 83],
    F6: ["F6", 117], F7: ["F7", 118], Tab: ["Tab", 9],
    ArrowUp: ["ArrowUp", 38], ArrowDown: ["ArrowDown", 40],
    Escape: ["Escape", 27], Enter: ["Enter", 13],
  };
  async function key(name, modifier) {
    await page.key(name, ...keys[name], modifier);
    await frames(2);
  }
  async function hit(action, name, modifier) {
    const before = await entries();
    await key(name, modifier);
    const delta = await entries() - before;
    const last = await ev("__taskdesk.dispatches().at(-1)?.[0]");
    if (delta !== 1 || last !== action) {
      throw new Error(`web S6 ${name}: expected one ${action} dispatch, got ${delta} (${last})`);
    }
  }
  const task = await select("MCP reload source");
  const titleField = '__b3.fieldAfter("Title")';
  await click(titleField);
  const detail = (await snapshot()).title;
  if (!detail || (await snapshot()).focused !== detail) throw new Error("web S6: expected focused detail field");
  await hit("focus_list", "F6");
  if ((await snapshot()).label !== "100k stress") throw new Error("web S6: F6 did not focus the list");
  await hit("focus_detail", "F6");
  if ((await snapshot()).focused !== detail) throw new Error("web S6: F6 did not focus the details");
  const missBefore = await lifecycle();
  await key("F7");
  const miss = await lifecycle() - missBefore;
  if (miss !== 0) throw new Error(`web S6: unmatched F7 entered JS ${miss} times`);

  async function saved(title) {
    await wait("the keymap save", `(() => {
      const s = __taskdesk.state();
      return !s.form.dirty && !s.form.in_flight &&
        s.rows.some(r => r.id === ${JSON.stringify(task)} && r.title === ${JSON.stringify(title)});
    })()`);
  }
  const keyboardTitle = "B3 shortcut " + nonce;
  await axSet(titleField, keyboardTitle);
  await hit("submit_edit", "s", mod);
  await saved(keyboardTitle);
  const paletteTitle = "B3 palette " + nonce;
  await axSet(titleField, paletteTitle);
  await hit("open_palette", "k", mod);
  const open = await snapshot();
  if (!open.pane || !open.query || open.focused !== open.query) {
    throw new Error(`web S6: expected focused palette input ${JSON.stringify(open)}`);
  }
  const trapBefore = await lifecycle();
  await key("Tab", "Shift");
  if ((await snapshot()).label !== "Close") throw new Error("web S6: Shift+Tab did not wrap to Close");
  await key("Tab");
  await key("s", mod);
  if ((await snapshot()).focused !== open.query || await lifecycle() !== trapBefore || !(await status()).dirty) {
    throw new Error("web S6: Tab escaped the palette or the outer Save shortcut fired");
  }
  await key("Tab");
  await hit("next_command", "ArrowDown");
  if (!await ev('Boolean(__b3.button("Run Focus task list"))')) throw new Error("web S6: Down did not select the next command");
  await hit("previous_command", "ArrowUp");
  await key("Tab", "Shift");
  if ((await snapshot()).focused !== open.query) throw new Error("web S6: Shift+Tab did not return to the input");

  const imeBefore = await lifecycle();
  const discardBefore = await ev("__taskdesk.stat(2)");
  await page.mark("ren wu");
  await wait("palette marked text", `__b3.fieldAfter("Command input")?.textContent === "ren wu"`, 5_000);
  await key("Enter");
  const marked = await snapshot();
  if (marked.text !== "ren wu" || marked.focused !== open.query) {
    throw new Error(`web S6: Enter interrupted the marked text ${JSON.stringify(marked)}`);
  }
  await page.commit("任务");
  await wait("palette committed text", `__b3.fieldAfter("Command input")?.textContent === "任务"`, 5_000);
  const ime = await lifecycle() - imeBefore;
  const discards = await ev("__taskdesk.stat(2)") - discardBefore;
  if (ime !== 0 || discards !== 0) throw new Error(`web S6 composition: JS entries=${ime}, discard_ime=${discards}`);

  await key("Tab", "Shift");
  if ((await snapshot()).label !== "Close") throw new Error("web S6: expected Close before Enter");
  await hit("close_palette", "Enter");
  const closed = await snapshot();
  if (closed.pane || closed.focused !== detail || !(await status()).dirty) {
    throw new Error(`web S6: Enter on Close did not restore focus and keep the draft dirty ${JSON.stringify(closed)}`);
  }
  await hit("open_palette", "k", mod);
  const reopened = await snapshot();
  if (reopened.text !== "" || reopened.focused !== open.query) throw new Error("web S6: opening did not clear the command input");
  await hit("close_palette", "Escape");
  const escaped = await snapshot();
  if (escaped.pane || escaped.focused !== detail) throw new Error(`web S6: Escape did not hide and restore ${JSON.stringify(escaped)}`);
  await hit("open_palette", "k", mod);
  await hit("run_palette", "Enter");
  await saved(paletteTitle);
  if ((await snapshot()).focused !== detail) throw new Error("web S6: running Save Task did not restore focus");
  await hit("open_palette", "k", mod);
  await key("Tab");
  await hit("next_command", "ArrowDown");
  await hit("run_palette", "Enter");
  if ((await snapshot()).label !== "100k stress") throw new Error("web S6: command did not focus the task list");
  await hit("open_palette", "k", mod);
  await key("Tab");
  await hit("previous_command", "ArrowUp");
  await hit("run_palette", "Enter");
  if ((await snapshot()).focused !== detail) throw new Error("web S6: command did not focus task details");
  const version = await ev("globalThis.__b3NbaxVersion");
  return {
    hit_js_entries: 1, miss_js_entries: miss, ime_js_entries: ime, discard_ime: discards,
    marked_kept: true, committed_text: "任务", trap: true, restored: true, nbax_version: version,
    keyboard_save: true, palette_save: true,
    close_enter_kept_draft: true, palette_input_reset: true, palette_focus_commands: true,
  };
}
