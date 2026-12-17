// Browser entry of the TaskDesk TSX slice: the same dist/app.bundle.js the
// macOS host runs, on NativeBit's Web host. Served by clients/tsx/serve_web.mjs,
// which also reverse-proxies the TaskDesk API on this origin.
//
// The bearer token comes from the dev server's /config.json and stays here:
// it is sent as an Authorization header on API requests and on the change
// stream, never in a URL, and never handed to Wasm or to the bundle.

import { startTsxApp } from "/platform/web_signal/js/nb_tsx_web_host.mjs";
import { connectFetchSse } from "/platform/web_signal/js/nb_fetch_sse.mjs";
import { connectHttpGroup } from "/platform/web/http_client.mjs";

const HTTP_CAPACITY = 4;

const config = await (await fetch("/config.json", { cache: "no-store" })).json();
const { default: app } = await import("/dist/app.bundle.js");
const templatesJson = await (await fetch("/dist/row_templates.ir.json")).text();
// The last few script actions, for acceptance harnesses. Action payloads are
// row keys and action names; secrets never travel through dispatch.
const dispatches = [];
const dispatch = app.dispatch;
app.dispatch = (...args) => {
  dispatches.push([args[0], args[1]]);
  if (dispatches.length > 32) dispatches.shift();
  const rc = dispatch(...args);
  if (rc === 0) wasm.td_action(args[0], args[1]);
  return rc;
};
const canvas = document.querySelector("#surface");
const mirror = document.querySelector("#mirror");

// Set once the pools and the stream below are wired: startTsxApp already
// steps once while mounting.
let hooks = null;
const session = await startTsxApp(canvas, mirror, "/taskdesk_tsx.wasm", {
  app, templatesJson,
  beforeStep: () => hooks?.before(),
  afterStep: () => hooks?.after(),
});
const wasm = session.exports;
if (wasm.td_init(location.origin, "tsx-web-" + crypto.randomUUID()) !== 0) {
  throw new Error("td_init refused");
}
wasm.td_configure_mcp(config.mcp?.server ?? "", config.mcp?.db ?? "");

const authorization = "Authorization: Bearer " + config.token;

/** One `connectHttpGroup` over the Wasm pool whose exports start with `prefix`. */
function httpGroup(prefix) {
  const field = name => wasm[prefix + name];
  return connectHttpGroup({
    exports: {
      request_count: () => field("request_count")(),
      request_ticket: index => field("request_ticket")(index),
      request_method: index => field("request_method")(index),
      request_url: index => field("request_url")(index),
      request_headers: index => {
        const headers = field("request_headers")(index);
        return headers ? headers + "\n" + authorization : authorization;
      },
      request_body: index => field("request_body")(index),
      // The clock only advances ahead of a step, and a reply may land after
      // an idle stretch.
      receive: (ticket, status, ms, body) => {
        wasm.td_now(performance.now());
        return field("receive")(ticket, status, ms, body);
      },
    },
    wake: session.wake,
  }, HTTP_CAPACITY);
}

const bridgeHttp = httpGroup("td_b_");
const listHttp = httpGroup("td_l_");

// Stream callbacks only queue and wake the session: what they queued is fed
// to Wasm ahead of the next step, never from inside one.
const streamQueue = [];
function queued(entry) {
  streamQueue.push(entry);
  session.wake();
}
const stream = connectFetchSse("/events", {
  token: config.token,
  onEvent: event => queued(["event", event.event, event.id ?? ""]),
  onOpen: () => queued(["link", "live"]),
  onError: () => queued(["link", "retrying"]),
  onAuthFailure: () => queued(["link", "revoked"]),
});

// Frames are only scheduled on demand: input, a stream event, an HTTP reply,
// a list retry coming due, or a step with work left. Waiting on the network
// schedules none. Before a step, what arrived is fed to Wasm; after it, the
// requests the step queued go out and a list retry delay is armed.
let disposed = false, retryTimer = 0;
hooks = {
  before() {
    if (disposed) return;
    wasm.td_now(performance.now());
    for (const [kind, a, b] of streamQueue.splice(0)) {
      if (kind === "event") wasm.td_sse_event(a, b);
      else wasm.td_sse_link(a);
    }
    bridgeHttp.beforeStep();
    listHttp.beforeStep();
  },
  after() {
    if (disposed) return;
    bridgeHttp.beforeStep();
    listHttp.beforeStep();
    clearTimeout(retryTimer);
    retryTimer = 0;
    const delay = wasm.td_next_wakeup_ms();
    if (delay >= 0) {
      retryTimer = setTimeout(() => {
        retryTimer = 0;
        session.wake();
      }, delay);
    }
  },
};
wasm.td_sse_link("connecting");
session.wake();

function dispose() {
  if (disposed) return;
  disposed = true;
  clearTimeout(retryTimer);
  stream.close();
  bridgeHttp.dispose();
  listHttp.dispose();
  session.dispose();
}
addEventListener("pagehide", dispose, { once: true });

// For acceptance harnesses driving the page over CDP. Nothing here holds the
// token.
globalThis.__taskdesk = Object.freeze({
  wasm,
  stat: kind => session.stat(kind),
  get appJsCalls() { return session.appJsCalls; },
  // Frames the session scheduled: unchanged while the page is idle.
  get rafCount() { return session.rafCount; },
  dispatches: () => dispatches.map((entry) => [...entry]),
  state: () => JSON.parse(wasm.td_state()),
  // The edit form's public status, read without syncing any widget.
  formStatus: () => JSON.parse(wasm.td_state()).form,
  dispose,
});
document.documentElement.dataset.ready = "1";
