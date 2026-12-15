#!/usr/bin/env python3
"""Verify TaskDesk over real REST, SSE, and newline-delimited MCP STDIO."""

import http.client
import json
import os
import re
import select
import shutil
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import closing, contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = ROOT / "_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe"
GUARD_MALLOC = Path("/usr/lib/libgmalloc.dylib")
TIMEOUT = 5
SSE_DEADLINE = 1.5
PROTOCOL_VERSION = "2025-11-25"
SEED_IDS = {"tsk_seed_welcome", "tsk_seed_agent", "tsk_seed_sse"}


@contextmanager
def launch(db, mode, env, *args):
    stdio = mode == "--stdio"
    log_path = db.with_name(db.name + mode + ".log")
    with log_path.open("wb") as log:
        process = subprocess.Popen(
            [str(BINARY), mode, "--db", str(db), *args],
            env=env,
            stdin=subprocess.PIPE if stdio else subprocess.DEVNULL,
            stdout=subprocess.PIPE if stdio else subprocess.DEVNULL,
            stderr=log,
        )
        try:
            yield process, log_path
            if stdio:
                process.stdin.close()
                assert process.wait(timeout=TIMEOUT) == 0, process.returncode
            elif process.returncode is None:
                process.terminate()
                code = process.wait(timeout=TIMEOUT)
                assert code in (0, -signal.SIGTERM), code
        except Exception:
            print(log_path.read_text(errors="replace"), file=sys.stderr, end="")
            raise
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=TIMEOUT)
            if stdio:
                process.stdin.close()
                process.stdout.close()


def bound_port(process, log):
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline and process.poll() is None:
        match = re.search(
            r"^Listening on http://127\.0\.0\.1:(\d+)$", log.read_text(), re.MULTILINE
        )
        if match:
            return int(match[1])
        time.sleep(0.01)
    raise RuntimeError("HTTP server did not report its bound port")


def request(port, method, path, expected, *, body=None, key=None, token="human-alice"):
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    if key is not None:
        headers["Idempotency-Key"] = key
    payload = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        payload = json.dumps(body).encode()
    with closing(
        http.client.HTTPConnection("127.0.0.1", port, timeout=TIMEOUT)
    ) as connection:
        connection.request(method, path, payload, headers)
        with connection.getresponse() as response:
            data = response.read()
            assert response.status == expected, (method, path, response.status, data)
    return json.loads(data), data


@contextmanager
def subscribe(port, last_id=None, path="/events"):
    headers = {"Authorization": "Bearer reader", "Accept": "text/event-stream"}
    if last_id is not None:
        headers["Last-Event-ID"] = str(last_id)
    with closing(
        http.client.HTTPConnection("127.0.0.1", port, timeout=TIMEOUT)
    ) as connection:
        connection.request("GET", path, headers=headers)
        sock = connection.sock
        with connection.getresponse() as response:
            assert response.status == 200, response.status
            assert response.getheader("Content-Type").startswith("text/event-stream")
            yield response, sock


def db_descriptors(pid, db):
    """Count the server's open descriptors on this database and its WAL files."""
    listing = subprocess.run(
        ["lsof", "-p", str(pid), "-Fn"], capture_output=True, text=True
    )
    names = [line for line in listing.stdout.splitlines() if line.startswith("n")]
    assert names, f"lsof reported no open files for pid {pid}"
    # The server's own stderr log sits beside the database and shares its name.
    return sum(1 for name in names if db.name in name and not name.endswith(".log"))


def reset_during_handshake(port, count=120):
    """Send `GET /events` and answer the response with an RST, not a FIN.

    A client that disappears this early makes the runtime skip the SSE producer
    entirely, so anything the handler opened before returning the response is
    never closed. The window closes once the response headers are out: measured
    against the unfixed server, an immediate reset stranded a connection about 4%
    of the time and a reset delayed by even half a millisecond never did. Hence
    the count, and hence no delay here.
    """
    for _ in range(count):
        sock = socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT)
        with closing(sock):
            sock.setsockopt(
                socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
            )
            sock.sendall(
                b"GET /events HTTP/1.1\r\n"
                b"Host: 127.0.0.1\r\n"
                b"Authorization: Bearer reader\r\n"
                b"Accept: text/event-stream\r\n\r\n"
            )


def reject_invalid_subject(directory, env):
    """`--subject` the contract cannot carry must stop the launch, not truncate."""
    longest = "y" * 64
    for label, subject in [
        ("blank", ""),
        ("whitespace", "   "),
        ("too-long", "z" * 65),
    ]:
        db = directory / f"subject-{label}.db"
        done = subprocess.run(
            [str(BINARY), "--stdio", "--db", str(db), "--subject", subject],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )
        assert done.returncode == 2, (label, done.returncode, done.stderr)
        assert "--subject must be 1 to 64 characters" in done.stderr, done.stderr
        assert not db.exists(), f"a {label} subject still created {db}"
    db = directory / "subject-longest.db"
    done = subprocess.run(
        [str(BINARY), "--stdio", "--db", str(db), "--subject", longest],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    assert done.returncode == 0, (done.returncode, done.stderr)
    assert db.exists(), "the longest representable subject was refused"


def changed(stream, deadline, *, seq, task_id, revision, actor, kind):
    response, sock = stream
    fields = {}
    while True:
        remaining = deadline - time.monotonic()
        assert remaining > 0, f"SSE changed event {seq} missed its deadline"
        sock.settimeout(remaining)
        try:
            line = response.readline()
        except TimeoutError as error:
            raise AssertionError(
                f"SSE changed event {seq} missed its deadline"
            ) from error
        assert line, "SSE stream closed before sending a change"
        line = line.decode().rstrip("\r\n")
        if not line and fields:
            break
        name, sep, value = line.partition(":")
        if sep and name in {"id", "event", "data"}:
            fields.setdefault(name, []).append(value.removeprefix(" "))
    assert time.monotonic() <= deadline, f"SSE changed event {seq} missed its deadline"
    assert fields.get("event") == ["changed"], fields
    assert fields.get("id") == [str(seq)], fields
    data = json.loads("\n".join(fields["data"]))
    assert (
        data["seq"],
        data["task_id"],
        data["revision"],
        data["actor"],
        data["kind"],
    ) == (
        seq,
        task_id,
        revision,
        actor,
        kind,
    ), data
    return int(fields["id"][0])


class McpStdio:
    def __init__(self, process):
        self.process = process
        self.buffer = bytearray()

    def send(self, method, params=None, request_id=None):
        frame = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            frame["params"] = params
        if request_id is not None:
            frame["id"] = request_id
        self.process.stdin.write(json.dumps(frame).encode() + b"\n")
        self.process.stdin.flush()

    def result(self, request_id):
        deadline = time.monotonic() + TIMEOUT
        fd = self.process.stdout.fileno()
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([fd], [], [], remaining)[0], (
                f"MCP STDIO response {request_id} timed out"
            )
            chunk = os.read(fd, 4096)
            assert chunk, f"MCP STDIO closed before response {request_id}"
            self.buffer.extend(chunk)
        line, _, self.buffer = self.buffer.partition(b"\n")
        response = json.loads(line)
        assert response.get("jsonrpc") == "2.0" and response.get("id") == request_id, (
            response
        )
        assert "error" not in response, response
        return response["result"]

    def initialize(self):
        self.send(
            "initialize",
            {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "taskdesk-e2e", "version": "1"},
            },
            request_id=1,
        )
        result = self.result(1)
        assert (
            result["protocolVersion"] == PROTOCOL_VERSION
            and "tools" in result["capabilities"]
        ), result
        self.send("notifications/initialized")


def assert_no_plaintext(db, secret):
    assert secret not in db.read_bytes(), db
    for suffix in ("-wal", "-shm"):
        path = db.with_name(db.name + suffix)
        try:
            raw = path.read_bytes()
        except FileNotFoundError:
            continue
        assert secret not in raw, path


def verify_sqlite(db, task_id, receipts):
    with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as sql:
        assert sql.execute("PRAGMA user_version").fetchone() == (0,)
        task_ids = sql.execute("SELECT id FROM tasks").fetchall()
        assert (
            len(task_ids) == len(SEED_IDS) and {row[0] for row in task_ids} == SEED_IDS
        ), task_ids
        rows = sql.execute(
            "SELECT tenant, subject, op_name, idem_key, status, payload_json"
            " FROM idempotency_receipts"
        ).fetchall()
        assert len(rows) == len(receipts), rows
        assert {
            (tenant, subject, op, key, status): json.loads(payload)
            for tenant, subject, op, key, status, payload in rows
        } == {
            ("local", subject, op, key.encode(), "ok"): payload
            for (subject, op, key), payload in receipts.items()
        }, rows
        changes = sql.execute(
            "SELECT seq, kind, revision, actor FROM change_log WHERE task_id = ? ORDER BY seq",
            (task_id,),
        ).fetchall()
        assert changes == [
            (1, "created", 1, "human-alice"),
            (2, "updated", 2, "human-alice"),
            (3, "updated", 3, "agent-stdio"),
            (4, "deleted", 3, "human-alice"),
        ], changes


def run_suite(db, env):
    create_key, patch_key, stdio_key, delete_key = (
        "e2e-create",
        "e2e-patch",
        "e2e-stdio-patch",
        "e2e-delete",
    )
    secret = "taskdesk-private-audit-marker-037f3d"
    create_body = {"title": "Cross-process task", "audit_note": secret}
    patch_body = {
        "title": "Updated over HTTP",
        "status": "blocked",
        "priority": 1,
        "needs_review": True,
        "expected_revision": 1,
        "audit_note": secret,
    }

    with launch(db, "--http", env, "--addr", "127.0.0.1:0") as (http, log):
        port = bound_port(http, log)
        listed, _ = request(port, "GET", "/tasks", 200)
        assert (
            len(listed["items"]) == 3
            and {row["id"] for row in listed["items"]} == SEED_IDS
        )

        # A connection reset during the `GET /events` handshake must leave no
        # SQLite connection behind.
        open_before = db_descriptors(http.pid, db)
        reset_during_handshake(port)
        time.sleep(0.5)
        open_after = db_descriptors(http.pid, db)
        assert open_after == open_before, (open_before, open_after)
        request(port, "GET", "/ping", 200, token=None)

        created, raw = request(
            port, "POST", "/tasks", 201, body=create_body, key=create_key
        )
        task_id = created["id"]
        assert {
            key: created[key]
            for key in ("title", "status", "priority", "needs_review", "revision")
        } == {
            "title": create_body["title"],
            "status": "open",
            "priority": 3,
            "needs_review": False,
            "revision": 1,
        }, created
        assert "audit_note" not in created and secret.encode() not in raw, created
        assert_no_plaintext(db, secret.encode())
        task_path = f"/tasks/{task_id}"

        with subscribe(port, last_id=1) as stream:
            patched, raw = request(
                port, "PATCH", task_path, 200, body=patch_body, key=patch_key
            )
            assert {
                key: patched[key]
                for key in ("title", "status", "priority", "needs_review")
            } == {
                key: patch_body[key]
                for key in ("title", "status", "priority", "needs_review")
            }, patched
            assert patched["revision"] == 2 and patched["id"] == task_id, patched
            assert "audit_note" not in patched and secret.encode() not in raw, patched
            conflict, _ = request(
                port, "PATCH", task_path, 409, body=patch_body, key="e2e-stale"
            )
            assert conflict["code"] == "task.revision_conflict", conflict
            # Receiving this event establishes that the subscriber has read its initial watermark.
            changed(
                stream,
                time.monotonic() + TIMEOUT,
                seq=2,
                task_id=task_id,
                revision=2,
                actor="human-alice",
                kind="updated",
            )

            with launch(db, "--stdio", env) as (stdio, _):
                mcp = McpStdio(stdio)
                mcp.initialize()
                start = time.monotonic()
                mcp.send(
                    "tools/call",
                    {
                        "name": "tasks_update",
                        "arguments": {
                            "id": task_id,
                            "title": "Updated over MCP STDIO",
                            "status": "done",
                            "expected_revision": 2,
                            "needs_review": False,
                            "priority": 5,
                            "audit_note": secret,
                        },
                        "_meta": {"idempotencyKey": stdio_key},
                    },
                    request_id=2,
                )
                last_id = changed(
                    stream,
                    start + SSE_DEADLINE,
                    seq=3,
                    task_id=task_id,
                    revision=3,
                    actor="agent-stdio",
                    kind="updated",
                )
                latency = time.monotonic() - start
                result = mcp.result(2)
                assert result["isError"] is False, result
                updated = result["structuredContent"]
                assert (updated["id"], updated["revision"], updated["updated_by"]) == (
                    task_id,
                    3,
                    "agent-stdio",
                ), updated
                assert "audit_note" not in updated and secret not in json.dumps(
                    result
                ), result

        delete_path = task_path + "?expected_revision=3"
        deleted, _ = request(port, "DELETE", delete_path, 200, key=delete_key)
        assert deleted == {"deleted_id": task_id, "final_revision": 3}, deleted
        with subscribe(port, last_id) as resumed:
            changed(
                resumed,
                time.monotonic() + TIMEOUT,
                seq=4,
                task_id=task_id,
                revision=3,
                actor="human-alice",
                kind="deleted",
            )

        # An empty `Last-Event-ID` must not shadow an explicit `?since=`.
        with subscribe(port, last_id="", path="/events?since=0") as blank:
            changed(
                blank,
                time.monotonic() + TIMEOUT,
                seq=1,
                task_id=task_id,
                revision=1,
                actor="human-alice",
                kind="created",
            )

        assert_no_plaintext(db, secret.encode())
        http.kill()
        assert http.wait(timeout=TIMEOUT) == -signal.SIGKILL

    with launch(db, "--http", env, "--addr", "127.0.0.1:0") as (http, log):
        port = bound_port(http, log)
        for method, path, key, body, status, expected in [
            ("POST", "/tasks", create_key, create_body, 201, created),
            ("PATCH", task_path, patch_key, patch_body, 200, patched),
            ("DELETE", delete_path, delete_key, None, 200, deleted),
        ]:
            replayed, _ = request(port, method, path, status, body=body, key=key)
            assert replayed == expected, (method, replayed, expected)
        missing, _ = request(port, "GET", task_path, 404)
        assert missing["code"] == "task.not_found", missing
        verify_sqlite(
            db,
            task_id,
            {
                ("human-alice", "tasks_create", create_key): created,
                ("human-alice", "tasks_update", patch_key): patched,
                ("agent-stdio", "tasks_update", stdio_key): updated,
                ("human-alice", "tasks_delete", delete_key): deleted,
            },
        )
    assert_no_plaintext(db, secret.encode())
    return latency


def main():
    assert shutil.which("lsof"), "lsof is required to check SSE descriptor leaks"
    subprocess.run(
        ["moon", "build", "--deny-warn", "--target", "native"],
        cwd=ROOT / "server",
        check=True,
    )
    with tempfile.TemporaryDirectory(prefix="taskdesk-e2e-") as directory:
        tmp = Path(directory)
        reject_invalid_subject(tmp, os.environ.copy())
        print("PASS --subject outside 1..64 exits 2 before the database is created")
        latency = run_suite(tmp / "normal.db", os.environ.copy())
        print(
            f"PASS REST writes, MCP STDIO/SSE ({latency:.3f}s), SSE resume, SIGKILL replay and SQLite checks"
        )
        if sys.platform == "darwin":
            assert GUARD_MALLOC.is_file(), (
                f"Guard Malloc library missing: {GUARD_MALLOC}"
            )
            env = {**os.environ, "DYLD_INSERT_LIBRARIES": str(GUARD_MALLOC)}
            latency = run_suite(tmp / "guard-malloc.db", env)
            print(f"PASS macOS Guard Malloc, full suite (MCP STDIO/SSE {latency:.3f}s)")


if __name__ == "__main__":
    main()
