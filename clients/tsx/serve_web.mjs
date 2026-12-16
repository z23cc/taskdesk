#!/usr/bin/env node
// Zero-dependency, same-origin dev server for the TaskDesk TSX Web client.
//
//   TASKDESK_TOKEN=human-alice node clients/tsx/serve_web.mjs \
//     --upstream 127.0.0.1:8787 [--listen 0] [--wasm <web.wasm>]
//
// It serves web/index.html, web/app.mjs, dist/, the Wasm module and the
// NativeBit browser modules, and reverse-proxies exactly the TaskDesk API
// routes (/tasks, /tasks/..., /events, /mcp) to one fixed upstream on
// loopback. Request headers pass through (Authorization, Last-Event-ID,
// Idempotency-Key, ...); responses stream unbuffered, so SSE works. The token
// is only ever an Authorization header: a request carrying one in its query
// string is refused, and the page learns it from /config.json.
//
// An upstream that resets a connection after the request went out leaves the
// write's outcome unknown, so the browser's connection is destroyed rather
// than answered: a synthetic 502 would turn "unknown" into "failed".

import { createServer, request as httpRequest } from "node:http";
import { readFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const TSX = dirname(fileURLToPath(import.meta.url));
const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".wasm": "application/wasm",
};
const HOP_BY_HOP = new Set([
  "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
  "trailer", "transfer-encoding", "upgrade", "host",
]);
const API_PATH = /^\/(?:tasks(?:\/[A-Za-z0-9_-]+)?|events|mcp)$/;
const NATIVEBIT_MODULE = /^\/platform\/(?:web|web_signal)\/js\/nb_[a-z0-9_]+\.mjs$|^\/platform\/web\/http_client\.mjs$/;
const SECRET_QUERY = /(?:^|&)(?:token|access_token|auth|authorization|bearer)=/i;

function parseArgs(argv) {
  const options = {
    listen: 0,
    upstream: undefined,
    wasm: join(TSX, "_build/wasm-gc/release/build/z23cc/taskdesk_tsx/web/web.wasm"),
    nativebit: resolve(TSX, "../../../nativebit"),
  };
  for (let i = 0; i < argv.length; i += 2) {
    const [flag, value] = [argv[i], argv[i + 1]];
    if (value === undefined) throw new Error(`${flag} needs a value`);
    if (flag === "--listen") options.listen = Number(value);
    else if (flag === "--upstream") options.upstream = value;
    else if (flag === "--wasm") options.wasm = resolve(value);
    else if (flag === "--nativebit") options.nativebit = resolve(value);
    else throw new Error(`unknown flag ${flag}`);
  }
  const match = /^(127\.0\.0\.1|localhost|\[::1\]):(\d{1,5})$/.exec(options.upstream ?? "");
  if (!match) throw new Error("--upstream must be a loopback host:port");
  options.upstreamHost = match[1] === "[::1]" ? "::1" : match[1];
  options.upstreamPort = Number(match[2]);
  return options;
}

/** Maps a static request path to a file, or `undefined` if it is not served. */
export function staticFile(path, options) {
  if (path === "/" || path === "/index.html") return join(TSX, "web/index.html");
  if (path === "/app.mjs") return join(TSX, "web/app.mjs");
  if (path === "/dist/app.bundle.js") return join(TSX, "dist/app.bundle.js");
  if (path === "/dist/row_templates.ir.json") return join(TSX, "dist/row_templates.ir.json");
  if (path === "/taskdesk_tsx.wasm") return options.wasm;
  if (NATIVEBIT_MODULE.test(path)) return join(options.nativebit, path.slice(1));
  return undefined;
}

/**
 * Classifies a request target: `{ kind: "api" | "static" | "config", path }`,
 * or `{ kind: "reject", status, reason }`.
 */
export function classify(method, target) {
  // Only origin-form targets: an absolute-form or authority-form target would
  // let a client aim the proxy somewhere else.
  if (typeof target !== "string" || !target.startsWith("/") || target.startsWith("//")) {
    return { kind: "reject", status: 400, reason: "origin-form request targets only" };
  }
  const at = target.indexOf("?");
  const path = at < 0 ? target : target.slice(0, at);
  const query = at < 0 ? "" : target.slice(at + 1);
  if (/%|\\|\/\.{1,2}(?:\/|$)/.test(path)) {
    return { kind: "reject", status: 400, reason: "encoded or dot path segments refused" };
  }
  if (SECRET_QUERY.test(query)) {
    return { kind: "reject", status: 400, reason: "credentials belong in the Authorization header" };
  }
  if (API_PATH.test(path)) return { kind: "api", path, target };
  if (method !== "GET" && method !== "HEAD") {
    return { kind: "reject", status: 405, reason: "static files are read-only" };
  }
  if (path === "/config.json") return { kind: "config", path };
  return { kind: "static", path };
}

function refuse(res, status, reason) {
  res.writeHead(status, { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" });
  res.end(reason + "\n");
}

function forwardHeaders(incoming, options) {
  const headers = {};
  for (const [name, value] of Object.entries(incoming)) {
    if (!HOP_BY_HOP.has(name)) headers[name] = value;
  }
  headers.host = `${options.upstreamHost}:${options.upstreamPort}`;
  return headers;
}

function proxy(req, res, route, options) {
  const upstream = httpRequest({
    host: options.upstreamHost,
    port: options.upstreamPort,
    method: req.method,
    path: route.target,
    headers: forwardHeaders(req.headers, options),
    agent: false,
  });
  let sent = false;
  upstream.on("response", (reply) => {
    const headers = {};
    for (const [name, value] of Object.entries(reply.headers)) {
      if (!HOP_BY_HOP.has(name)) headers[name] = value;
    }
    res.writeHead(reply.statusCode ?? 502, headers);
    res.flushHeaders();
    reply.on("data", (chunk) => res.write(chunk));
    reply.on("end", () => res.end());
    reply.on("error", () => res.destroy());
    reply.on("aborted", () => res.destroy());
  });
  upstream.on("error", (error) => {
    // Refused before anything was sent: the request certainly did not land.
    if (!sent && !res.headersSent && error.code === "ECONNREFUSED") {
      refuse(res, 502, "upstream unavailable");
      return;
    }
    res.destroy();
  });
  upstream.on("socket", (socket) => socket.once("connect", () => (sent = true)));
  // The browser hung up (an SSE reconnect, a cancelled fetch): drop the leg.
  res.on("close", () => {
    if (!res.writableFinished) upstream.destroy();
  });
  req.pipe(upstream);
}

export async function startServer(options) {
  const server = createServer(async (req, res) => {
    // Chrome silently re-sends a request whose reused keep-alive connection
    // resets before any reply byte: a lost write reply would be replayed
    // behind the client's back. No connection is reused, so it never is.
    res.shouldKeepAlive = false;
    const route = classify(req.method, req.url);
    if (route.kind === "reject") return refuse(res, route.status, route.reason);
    if (route.kind === "api") return proxy(req, res, route, options);
    if (route.kind === "config") {
      res.writeHead(200, { "content-type": TYPES[".json"], "cache-control": "no-store" });
      res.end(JSON.stringify({ token: options.token }));
      return;
    }
    const file = staticFile(route.path, options);
    if (!file) return refuse(res, 404, "not found");
    try {
      const body = await readFile(file);
      const type = TYPES[file.slice(file.lastIndexOf("."))] ?? "application/octet-stream";
      res.writeHead(200, { "content-type": type, "cache-control": "no-store" });
      res.end(req.method === "HEAD" ? undefined : body);
    } catch {
      refuse(res, 404, "not found");
    }
  });
  await new Promise((done) => server.listen(options.listen, "127.0.0.1", done));
  return server;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const options = parseArgs(process.argv.slice(2));
  options.token = process.env.TASKDESK_TOKEN ?? "human-alice";
  const server = await startServer(options);
  console.log(`serve_web listening on http://127.0.0.1:${server.address().port}`);
  for (const signal of ["SIGINT", "SIGTERM"]) {
    process.on(signal, () => server.close(() => process.exit(0)));
  }
}
