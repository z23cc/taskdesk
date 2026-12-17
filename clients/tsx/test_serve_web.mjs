import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer, request } from "node:http";
import { test } from "node:test";
import { classify, parseArgs, startServer } from "./serve_web.mjs";

const LOOPBACK = "127.0.0.1";
const TOKEN = "test-config-token";

test("classify refuses non-origin targets, unsafe paths and query credentials", () => {
  for (const target of [
    "http://evil.invalid/tasks",
    "evil.invalid:80",
    "//evil.invalid/tasks",
    "/dist/../app.mjs",
    "/dist/%2e%2e/app.mjs",
    "/tasks%2Ftask-1",
    "/dist\\app.mjs",
    "/tasks?token=test",
    "/events?filter=open&AcCeSs_ToKeN=test",
    "/mcp?AUTHORIZATION=test",
  ]) {
    const result = classify("GET", target);
    assert.equal(result.kind, "reject", target);
    assert.equal(result.status, 400, target);
  }
  for (const path of ["/", "/app.mjs", "/config.json"]) {
    const result = classify("POST", path);
    assert.equal(result.kind, "reject", path);
    assert.equal(result.status, 405, path);
  }
});

test("classify refuses encoded, separator and renamed query credentials", () => {
  for (const target of [
    "/tasks?%74oken=test",
    "/tasks?%2574oken=test",
    "/tasks?token%3Dtest",
    "/tasks?view=full%26token%3Dtest",
    "/tasks?view=full;token=test",
    "/events?Access-Token=test",
    "/events?accessToken=test",
    "/events?id_token=test",
    "/mcp?x-auth=test",
    "/mcp?Bearer=test",
    "/tasks?view=full&auth+=test",
  ]) {
    const result = classify("GET", target);
    assert.equal(result.kind, "reject", target);
    assert.equal(result.status, 400, target);
    assert.match(result.reason, /Authorization header/, target);
  }
  for (const target of ["/tasks?view=%ZZ", "/tasks?%E0%A4%A=1"]) {
    assert.deepEqual(
      classify("GET", target),
      { kind: "reject", status: 400, reason: "malformed query encoding" },
      target,
    );
  }
});

test("parseArgs accepts only loopback upstreams with a port in 1..=65535", () => {
  for (const upstream of ["127.0.0.1:0", "127.0.0.1:65536", "localhost:99999", "example.com:80"]) {
    assert.throws(() => parseArgs(["--upstream", upstream]), /--upstream/, upstream);
  }
  assert.throws(() => parseArgs(["--upstream", "127.0.0.1:8787", "--listen", "70000"]), /--listen/);
  for (const [upstream, host, port] of [
    ["127.0.0.1:1", "127.0.0.1", 1],
    ["localhost:65535", "localhost", 65535],
    ["[::1]:8787", "::1", 8787],
  ]) {
    const options = parseArgs(["--upstream", upstream]);
    assert.equal(options.upstreamHost, host);
    assert.equal(options.upstreamPort, port);
  }
});

test("classify preserves origin-form API targets", () => {
  for (const [method, path, query = ""] of [
    ["GET", "/tasks", "?q=hello%20world"],
    ["GET", "/tasks", "?q=author%3Dme;author=you"],
    ["PATCH", "/tasks/tsk_1-2"],
    ["GET", "/events"],
    ["POST", "/mcp"],
  ]) {
    const target = path + query;
    assert.deepEqual(classify(method, target), { kind: "api", path, target });
  }
});

async function close(server) {
  const closed = once(server, "close");
  server.close();
  server.closeAllConnections();
  await closed;
}

async function listen(handler) {
  const server = createServer(handler);
  server.listen(0, LOOPBACK);
  await once(server, "listening");
  return server;
}

async function proxy(t, upstreamPort, options = {}) {
  const server = await startServer({
    listen: 0,
    upstreamHost: LOOPBACK,
    upstreamPort,
    token: TOKEN,
    wasm: "unused-test-fixture.wasm",
    nativebit: ".",
    ...options,
  });
  t.after(() => close(server));
  return server.address().port;
}

async function upstream(t, handler) {
  const server = await listen(handler);
  t.after(() => close(server));
  return server.address().port;
}

function send(port, path, { method = "GET", headers, body } = {}) {
  return new Promise((resolve, reject) => {
    const req = request({ host: LOOPBACK, port, path, method, headers }, resolve);
    req.setTimeout(3_000, () => req.destroy(new Error(`request timed out: ${path}`)));
    req.on("error", reject);
    req.end(body);
  });
}

function assertResponse(res, status) {
  assert.equal(res.statusCode, status);
  assert.equal(res.headers.connection, "close");
  assert.equal(res.headers["keep-alive"], undefined);
  assert.ok(!JSON.stringify(res.headers).includes(TOKEN));
}

async function read(res) {
  res.setEncoding("utf8");
  let body = "";
  for await (const chunk of res) body += chunk;
  return body;
}

test("proxy preserves end-to-end request headers and strips hop-by-hop headers", { timeout: 5_000 }, async (t) => {
  const upstreamPort = await upstream(t, async (req, res) => {
    const body = await read(req);
    res.writeHead(200, {
      "content-type": "application/json",
      connection: "keep-alive",
      "keep-alive": "timeout=17",
      "proxy-authenticate": "Basic realm=test",
    });
    res.end(JSON.stringify({ headers: req.headers, url: req.url, method: req.method, body }));
  });
  const port = await proxy(t, upstreamPort);
  const body = '{"title":"edited"}';
  const forwarded = {
    authorization: `Bearer ${TOKEN}`,
    "last-event-id": "event-15",
    "idempotency-key": "update-15",
  };
  const res = await send(port, "/tasks/tsk_1?view=full", {
    method: "PATCH",
    body,
    headers: {
      ...forwarded,
      host: `localhost:${port}`,
      connection: "keep-alive",
      "keep-alive": "timeout=8",
      "proxy-authorization": "Basic proxy-only",
      te: "trailers",
      "content-length": Buffer.byteLength(body),
    },
  });
  assertResponse(res, 200);
  assert.equal(res.headers["proxy-authenticate"], undefined);
  const observed = JSON.parse(await read(res));
  assert.equal(observed.url, "/tasks/tsk_1?view=full");
  assert.equal(observed.method, "PATCH");
  assert.equal(observed.body, body);
  for (const [name, value] of Object.entries(forwarded)) {
    assert.equal(observed.headers[name], value, name);
  }
  assert.equal(observed.headers.host, `${LOOPBACK}:${upstreamPort}`);
  assert.equal(observed.headers.connection, "close");
  for (const name of ["keep-alive", "proxy-authorization", "te"]) {
    assert.equal(observed.headers[name], undefined, name);
  }
});

test("proxy streams the first SSE event before upstream sends a second", { timeout: 5_000 }, async (t) => {
  const first = "id: 1\ndata: first\n\n";
  const second = "id: 2\ndata: second\n\n";
  const { promise: firstReceived, resolve: releaseSecond } = Promise.withResolvers();
  let secondSent = false;
  const upstreamPort = await upstream(t, async (_req, res) => {
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(first);
    await firstReceived;
    secondSent = true;
    res.end(second);
  });
  const port = await proxy(t, upstreamPort);
  const res = await send(port, "/events");
  assertResponse(res, 200);
  assert.equal(res.headers["content-type"], "text/event-stream");
  res.setEncoding("utf8");
  let body = "";
  try {
    for await (const chunk of res) {
      body += chunk;
      if (body === first) {
        assert.equal(secondSent, false);
        releaseSecond();
      }
    }
  } finally {
    releaseSecond();
  }
  assert.equal(body, first + second);
});

test("proxy aborts its upstream SSE request when the client disconnects", { timeout: 5_000 }, async (t) => {
  const { promise: closed, resolve: recordClose } = Promise.withResolvers();
  const upstreamPort = await upstream(t, (_req, res) => {
    res.once("close", () => recordClose(res.writableFinished));
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write("data: waiting\n\n");
  });
  const port = await proxy(t, upstreamPort);
  const res = await send(port, "/events");
  assertResponse(res, 200);
  res.destroy();
  assert.equal(await closed, false);
});

test("a reset after upstream reads the request reaches the client as a connection error", { timeout: 5_000 }, async (t) => {
  let received;
  const upstreamPort = await upstream(t, async (req) => {
    received = await read(req);
    req.socket.destroy();
  });
  const port = await proxy(t, upstreamPort);
  const body = '{"title":"possibly committed"}';
  await assert.rejects(send(port, "/tasks/tsk_1", {
    method: "PATCH",
    body,
    headers: { "content-length": Buffer.byteLength(body) },
  }), { code: "ECONNRESET" });
  assert.equal(received, body);
});

test("refused upstream connection produces HTTP 502", { timeout: 5_000 }, async (t) => {
  const server = await listen();
  const upstreamPort = server.address().port;
  await close(server);
  const port = await proxy(t, upstreamPort);
  const res = await send(port, "/tasks");
  assertResponse(res, 502);
  assert.match(await read(res), /upstream unavailable/);
});

function assertPrivate(res) {
  assert.equal(res.headers["cache-control"], "no-store");
  assert.equal(res.headers["cross-origin-resource-policy"], "same-origin");
  assert.equal(res.headers["x-content-type-options"], "nosniff");
}

test("only the loopback page itself may read the config or reach the API", { timeout: 5_000 }, async (t) => {
  let reached = 0;
  const upstreamPort = await upstream(t, (_req, res) => {
    reached += 1;
    res.writeHead(200, { "content-type": "application/json", "cache-control": "max-age=600" });
    res.end("{}");
  });
  const port = await proxy(t, upstreamPort);
  const page = `http://127.0.0.1:${port}`;
  const refused = [
    { host: `rebound.example:${port}` },
    { host: "127.0.0.1:1" },
    { host: `127.0.0.1:${port}.evil.example` },
    { "sec-fetch-site": "cross-site" },
    { "sec-fetch-site": "same-site" },
    { origin: "http://rebound.example" },
    { origin: `http://rebound.example:${port}` },
    { origin: "null" },
    { origin: `https://127.0.0.1:${port}` },
  ];
  for (const path of ["/config.json", "/tasks"]) {
    for (const headers of refused) {
      const res = await send(port, path, { headers });
      assertResponse(res, 403);
      assertPrivate(res);
      assert.ok(!(await read(res)).includes(TOKEN), `${path} ${JSON.stringify(headers)}`);
    }
  }
  const navigated = await send(port, "/config.json", {
    headers: { "sec-fetch-mode": "navigate", "sec-fetch-site": "none" },
  });
  assertResponse(navigated, 403);
  assert.ok(!(await read(navigated)).includes(TOKEN));
  assert.equal(reached, 0);

  const pageHeaders = { origin: page, "sec-fetch-site": "same-origin", "sec-fetch-mode": "cors" };
  for (const host of [`127.0.0.1:${port}`, `localhost:${port}`, `LOCALHOST:${port}`]) {
    const config = await send(port, "/config.json", { headers: { ...pageHeaders, host } });
    assertResponse(config, 200);
    assertPrivate(config);
    assert.deepEqual(JSON.parse(await read(config)), { token: TOKEN });
  }
  const api = await send(port, "/tasks", { headers: pageHeaders });
  assertResponse(api, 200);
  assertPrivate(api);
  await read(api);
  assert.equal(reached, 1);
});

test("config returns a token in non-cacheable JSON and the server emits no token URL", { timeout: 5_000 }, async (t) => {
  const port = await proxy(t, 0);
  const config = await send(port, "/config.json");
  assertResponse(config, 200);
  assertPrivate(config);
  assert.deepEqual(JSON.parse(await read(config)), { token: TOKEN });

  for (const [path, code] of [
    ["/", 200],
    ["/missing", 404],
    [`/tasks?token=${TOKEN}`, 400],
  ]) {
    const res = await send(port, path);
    assertResponse(res, code);
    assert.ok(!(await read(res)).includes(TOKEN));
  }
});

test("config exposes STDIO MCP only when both paths are provided", { timeout: 5_000 }, async (t) => {
  const server = "/path with spaces/taskdesk";
  const db = "/tasks/it's a db.sqlite";
  const options = parseArgs(["--upstream", "127.0.0.1:8787", "--server-bin", server, "--db", db]);
  assert.equal(options.serverBin, server);
  assert.equal(options.db, db);
  for (const [paths, expected] of [
    [{ serverBin: server }, { token: TOKEN }],
    [{ serverBin: server, db }, { token: TOKEN, mcp: { server, db } }],
  ]) {
    const port = await proxy(t, 0, paths);
    const config = await send(port, "/config.json");
    assertResponse(config, 200);
    assert.deepEqual(JSON.parse(await read(config)), expected);
  }
});
