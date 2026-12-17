#!/usr/bin/env python3
"""A transparent HTTP reverse proxy that can lose exactly one response.

It exists to produce the one failure `op_binding` cannot be talked into faking:
a write that really did commit, whose reply never reaches the client. The
proxy forwards that request to the real server, reads the complete reply, then
cuts the client's connection before sending any response bytes. The client sees a reset mid-transfer, which
is `TransportOutcome::Lost`, which is `ResponseLost`, which freezes the intent
under its original idempotency key.

Streaming is byte-for-byte and never buffered to completion, so `GET /events`
works through it and the desktop's SSE link behaves exactly as it does against
the server directly.

Admin surface (same port, so a client needs one base URL):

    POST /__drop_next   arm the drop and close the gate
    GET  /__gate        200 once the gate is open, 409 while it is closed
    POST /__open_gate   open the gate
    POST /__upstream    re-point upstream; body is `host:port`
    GET  /__state       a JSON snapshot, for debugging
    POST /__hold_list   hold the next GET /tasks until released
    POST /__fail_list   release the held GET /tasks with HTTP 503
    POST /__fail_task   return HTTP 503 for the next task detail read
    POST /__collide     return a key-collision fault for the next task write

The gate is how the harness tells the desktop "the server has been killed,
restarted and written to; go ahead and replay". Arming a drop closes it, so the
desktop cannot race past it: the only way through is for the harness to open it.
"""

import json
import socket
import socketserver
import struct
import sys
import threading

WRITE_METHODS = {"POST", "PATCH", "PUT", "DELETE"}
CHUNK = 65536
UPSTREAM_CONNECT_TIMEOUT = 5


class Control:
    """Shared, lock-guarded proxy state."""

    def __init__(self, upstream):
        self.lock = threading.Lock()
        self.upstream = upstream
        self.drop_armed = False
        self.gate_open = True
        self.dropped = 0
        self.forwarded = 0
        self.list_armed = False
        self.list_held = False
        self.list_release = threading.Event()
        self.faults = set()

    def arm_fault(self, kind):
        with self.lock:
            self.faults.add(kind)

    def claim_fault(self, kind):
        with self.lock:
            if kind not in self.faults:
                return False
            self.faults.remove(kind)
            return True

    def arm_drop(self):
        with self.lock:
            self.drop_armed = True
            # Closed together with arming, so the client that is about to lose a
            # response cannot reach the gate before the harness has reacted.
            self.gate_open = False

    def claim_drop(self):
        """Take the armed drop, if this is the request that gets it."""
        with self.lock:
            if not self.drop_armed:
                return False
            self.drop_armed = False
            self.dropped += 1
            return True

    def arm_list(self):
        with self.lock:
            self.list_release.clear()
            self.list_armed = True

    def claim_list(self):
        with self.lock:
            if not self.list_armed:
                return False
            self.list_armed = False
            self.list_held = True
            return True

    def release_list(self):
        with self.lock:
            self.list_held = False
            self.list_release.set()

    def open_gate(self):
        with self.lock:
            self.gate_open = True

    def is_gate_open(self):
        with self.lock:
            return self.gate_open

    def set_upstream(self, upstream):
        with self.lock:
            self.upstream = upstream

    def get_upstream(self):
        with self.lock:
            return self.upstream

    def count_forwarded(self):
        with self.lock:
            self.forwarded += 1

    def snapshot(self):
        with self.lock:
            return {
                "upstream": f"{self.upstream[0]}:{self.upstream[1]}",
                "drop_armed": self.drop_armed,
                "gate_open": self.gate_open,
                "dropped": self.dropped,
                "forwarded": self.forwarded,
                "list_held": self.list_held,
            }


def read_headers(stream):
    """Read a request line and its headers. Returns (line, raw, headers)."""
    request_line = stream.readline(CHUNK)
    if not request_line:
        return None, b"", {}
    raw = bytearray(request_line)
    headers = {}
    while True:
        line = stream.readline(CHUNK)
        if not line:
            break
        raw.extend(line)
        if line in (b"\r\n", b"\n"):
            break
        name, sep, value = line.decode("latin-1").partition(":")
        if sep:
            headers[name.strip().lower()] = value.strip()
    return request_line.decode("latin-1").rstrip("\r\n"), bytes(raw), headers


def reply(stream, status, reason, payload=b"", content_type="text/plain"):
    stream.write(
        f"HTTP/1.1 {status} {reason}\r\n"
        f"Content-Type: {content_type}\r\n"
        f"Content-Length: {len(payload)}\r\n"
        "Connection: close\r\n\r\n".encode("latin-1")
        + payload
    )
    stream.flush()


def rewrite_request(raw, headers):
    """Force `Connection: close` so every reply is delimited by EOF.

    Which is what makes relaying trivial and correct for both a JSON body and an
    endless event stream: there is exactly one framing rule to honour.
    """
    lines = raw.split(b"\r\n")
    kept = [
        line
        for line in lines[1:]
        if line and not line.lower().startswith((b"connection:", b"keep-alive:"))
    ]
    return b"\r\n".join([lines[0], *kept, b"Connection: close", b"", b""])


class ProxyHandler(socketserver.StreamRequestHandler):
    # The client is answered as the bytes arrive; no read deadline, because a
    # live SSE stream is idle between heartbeats by design.
    timeout = None
    disable_nagle_algorithm = True

    @property
    def control(self):
        return self.server.control

    def handle(self):
        request_line, raw, headers = read_headers(self.rfile)
        if request_line is None:
            return
        parts = request_line.split()
        if len(parts) < 2:
            reply(self.wfile, 400, "Bad Request", b"malformed request line\n")
            return
        method, path = parts[0], parts[1]
        if path.startswith("/__"):
            self.admin(method, path, headers)
            return
        body = b""
        length = headers.get("content-length")
        if length and length.isdigit():
            body = self.rfile.read(int(length))
        if method == "GET" and path.split("?", 1)[0] == "/tasks" and self.control.claim_list():
            self.control.list_release.wait(15)
            reply(self.wfile, 503, "Service Unavailable", b"retry the list\n")
            return
        if path.startswith("/tasks/"):
            if method == "GET" and self.control.claim_fault("fail_task"):
                reply(self.wfile, 503, "Service Unavailable", b"retry the task read\n")
                return
            if method in WRITE_METHODS and self.control.claim_fault("collide"):
                payload = json.dumps({
                    "code": "idempotency.digest_mismatch",
                    "message": "The key already belongs to different inputs",
                    "write_outcome": "known",
                }).encode()
                reply(self.wfile, 409, "Conflict", payload, content_type="application/problem+json")
                return
        self.relay(method, raw, body)

    def admin(self, method, path, headers):
        route = path.split("?", 1)[0]
        if route == "/__drop_next" and method == "POST":
            self.control.arm_drop()
            reply(self.wfile, 200, "OK", b"armed\n")
        elif route == "/__open_gate" and method == "POST":
            self.control.open_gate()
            reply(self.wfile, 200, "OK", b"open\n")
        elif route == "/__hold_list" and method == "POST":
            self.control.arm_list()
            reply(self.wfile, 200, "OK", b"armed\n")
        elif route == "/__fail_list" and method == "POST":
            self.control.release_list()
            reply(self.wfile, 200, "OK", b"released\n")
        elif route in ("/__fail_task", "/__collide") and method == "POST":
            self.control.arm_fault(route[3:])
            reply(self.wfile, 200, "OK", b"armed\n")
        elif route == "/__gate" and method == "GET":
            if self.control.is_gate_open():
                reply(self.wfile, 200, "OK", b"open\n")
            else:
                reply(self.wfile, 409, "Conflict", b"closed\n")
        elif route == "/__upstream" and method == "POST":
            length = headers.get("content-length")
            payload = self.rfile.read(int(length)) if length and length.isdigit() else b""
            host, _, port = payload.decode().strip().partition(":")
            if not host or not port.isdigit():
                reply(self.wfile, 400, "Bad Request", b"expected host:port\n")
                return
            self.control.set_upstream((host, int(port)))
            reply(self.wfile, 200, "OK", b"repointed\n")
        elif route == "/__state" and method == "GET":
            payload = json.dumps(self.control.snapshot()).encode()
            reply(self.wfile, 200, "OK", payload, content_type="application/json")
        else:
            reply(self.wfile, 404, "Not Found", b"no such admin route\n")

    def cut_client(self):
        """Close with a reset rather than a FIN.

        A FIN would hand libcurl a clean end-of-stream, which for a reply it has
        not started reading looks like an empty response rather than a lost one.
        `SO_LINGER` with a zero timeout sends RST instead, so the transfer aborts
        and the outcome really is unknown to the client.
        """
        try:
            self.connection.setsockopt(
                socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
            )
            self.connection.close()
        except OSError:
            pass

    def relay(self, method, raw, body):
        host, port = self.control.get_upstream()
        try:
            upstream = socket.create_connection(
                (host, port), timeout=UPSTREAM_CONNECT_TIMEOUT
            )
        except OSError as error:
            reply(self.wfile, 502, "Bad Gateway", f"upstream: {error}\n".encode())
            return
        drop = method in WRITE_METHODS and self.control.claim_drop()
        with upstream:
            upstream.settimeout(None)
            upstream.sendall(rewrite_request(raw, {}) + body)
            self.control.count_forwarded()
            if drop:
                # Read the reply to completion first. That is what makes the
                # write definitely committed and durably recorded upstream
                # before the client is told nothing at all.
                while True:
                    try:
                        if not upstream.recv(CHUNK):
                            break
                    except OSError:
                        break
                self.cut_client()
                return
            while True:
                try:
                    chunk = upstream.recv(CHUNK)
                except OSError:
                    break
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                    self.wfile.flush()
                except OSError:
                    # The client hung up -- an SSE subscriber reconnecting, for
                    # instance. Dropping the upstream leg is the right answer.
                    break


class ProxyServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, address, control):
        self.control = control
        super().__init__(address, ProxyHandler)


def main(argv):
    listen_port = 0
    upstream = None
    index = 1
    while index < len(argv):
        if argv[index] == "--listen" and index + 1 < len(argv):
            listen_port = int(argv[index + 1])
            index += 2
        elif argv[index] == "--upstream" and index + 1 < len(argv):
            host, _, port = argv[index + 1].partition(":")
            upstream = (host, int(port))
            index += 2
        else:
            index += 1
    if upstream is None:
        print("usage: drop_proxy.py --upstream host:port [--listen port]", file=sys.stderr)
        return 2
    server = ProxyServer(("127.0.0.1", listen_port), Control(upstream))
    # The harness reads this line to learn the port when it asked for any.
    print(f"drop_proxy listening on http://127.0.0.1:{server.server_address[1]}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.shutdown()
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
