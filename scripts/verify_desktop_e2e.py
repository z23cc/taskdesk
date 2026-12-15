#!/usr/bin/env python3
"""End-to-end acceptance for the TaskDesk macOS desktop client.

Real processes only, every time, from an empty database:

  * `server --http` on a persistent SQLite file,
  * `drop_proxy.py` in front of it, so one write really does lose its reply,
  * an independent `server --stdio` process writing the same file,
  * `taskdesk_desktop --smoke`, the shipping client with the window left off.

The desktop prints one marker line per milestone; this script reads them to know
when to drive the external agent and when to kill and restart the server, and
re-opens the proxy's gate to let the desktop continue. Everything the desktop
cannot see for itself -- what is actually on disk, how many receipts exist, how
long the change stream took -- is asserted here against the SQLite file.
"""

import json
import os
import re
import select
import shlex
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SERVER_BIN = ROOT / "_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe"
DESKTOP_BIN = (
    ROOT / "desktop/_build/native/debug/build/z23cc/taskdesk_desktop/taskdesk_desktop.exe"
)
NATIVEBIT_HOST = ROOT.parent / "nativebit/_build/macos/libnb_host_macos.a"
PROXY = ROOT / "scripts/drop_proxy.py"

BOOT_TIMEOUT = 20
MARKER_TIMEOUT = 150
# The plan's budget for a cross-process write reaching a subscriber: the server
# probes the shared `change_log` watermark every 250 ms, so 2 s is ~8 probes.
SSE_BUDGET = 2.0
PROTOCOL_VERSION = "2025-11-25"
AUDIT_MARKER = b"desktop-audit-marker-91f3ad"
REPLAY_TITLE = "丢响应重放 Replay"
HUMAN_TITLE = "人类草稿 Human draft"


def build():
    if not NATIVEBIT_HOST.is_file():
        subprocess.run(
            ["bash", str(ROOT.parent / "nativebit/scripts/build_macos_host.sh")],
            check=True,
        )
    subprocess.run(
        ["moon", "build", "--deny-warn", "--target", "native", "./cmd/main"],
        cwd=ROOT / "server",
        check=True,
    )
    subprocess.run(
        ["moon", "build", "--deny-warn", "--target", "native", "."],
        cwd=ROOT / "desktop",
        check=True,
    )
    assert SERVER_BIN.is_file(), SERVER_BIN
    assert DESKTOP_BIN.is_file(), DESKTOP_BIN


class Http:
    """One `server --http` process on an ephemeral port."""

    def __init__(self, db, log_path):
        self.db = db
        self.log_path = log_path
        self.log = log_path.open("wb")
        self.process = subprocess.Popen(
            [str(SERVER_BIN), "--http", "--addr", "127.0.0.1:0", "--db", str(db)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=self.log,
        )
        self.port = self._bound_port()

    def _bound_port(self):
        deadline = time.monotonic() + BOOT_TIMEOUT
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise RuntimeError(
                    f"the server exited with {self.process.returncode}:\n"
                    f"{self.log_path.read_text(errors='replace')}"
                )
            match = re.search(
                r"^Listening on http://127\.0\.0\.1:(\d+)$",
                self.log_path.read_text(errors="replace"),
                re.MULTILINE,
            )
            if match:
                return int(match[1])
            time.sleep(0.01)
        raise RuntimeError("the server never reported its bound port")

    def kill(self):
        """SIGKILL, so nothing gets a chance to flush or shut down cleanly."""
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGKILL)
        self.process.wait(timeout=BOOT_TIMEOUT)
        self.log.close()

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=BOOT_TIMEOUT)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=BOOT_TIMEOUT)
        if not self.log.closed:
            self.log.close()


class Proxy:
    def __init__(self, upstream_port, log_path):
        self.log_path = log_path
        self.process = subprocess.Popen(
            [
                sys.executable,
                "-I",
                str(PROXY),
                "--upstream",
                f"127.0.0.1:{upstream_port}",
                "--listen",
                "0",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=log_path.open("wb"),
            text=True,
        )
        line = self.process.stdout.readline()
        match = re.search(r"http://127\.0\.0\.1:(\d+)", line)
        if not match:
            raise RuntimeError(f"the drop proxy did not report a port: {line!r}")
        self.port = int(match[1])

    @property
    def base_url(self):
        return f"http://127.0.0.1:{self.port}"

    def admin(self, method, path, body=None):
        import http.client

        with closing(
            http.client.HTTPConnection("127.0.0.1", self.port, timeout=BOOT_TIMEOUT)
        ) as connection:
            payload = body.encode() if body is not None else None
            headers = {"Content-Length": str(len(payload))} if payload else {}
            connection.request(method, path, payload, headers)
            with connection.getresponse() as response:
                return response.status, response.read()

    def state(self):
        _, payload = self.admin("GET", "/__state")
        return json.loads(payload)

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=BOOT_TIMEOUT)
            except subprocess.TimeoutExpired:
                self.process.kill()


class Desktop:
    """`taskdesk_desktop --smoke`, read one marker line at a time."""

    PREFIX = "[taskdesk] "

    def __init__(self, base_url, db, log_path, harness=True):
        self.log_path = log_path
        argv = [
            str(DESKTOP_BIN),
            "--smoke",
            "--url",
            base_url,
            "--db",
            str(db),
            "--server-bin",
            str(SERVER_BIN),
            "--token",
            "human-alice",
        ]
        if harness:
            argv.append("--harness")
        self.process = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=log_path.open("wb"),
        )
        self.lines = []
        # Read with `os.read` into our own buffer rather than through a
        # `TextIOWrapper`. `readline` would pull a whole block off the pipe, so
        # markers printed in a burst would sit unseen in Python's buffer while
        # `select` reported nothing further to read -- which is exactly the state
        # the desktop goes quiet in after AWAIT_STDIO and AWAIT_RESTART.
        self.buffer = bytearray()

    def read_line(self, timeout):
        deadline = time.monotonic() + timeout
        fd = self.process.stdout.fileno()
        while True:
            while b"\n" in self.buffer:
                raw, _, self.buffer = self.buffer.partition(b"\n")
                line = raw.decode("utf-8", "replace").rstrip("\r")
                self.lines.append(line)
                if line.startswith(self.PREFIX):
                    return line[len(self.PREFIX) :]
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(
                    f"the desktop printed nothing for {timeout}s\n{self.transcript()}"
                )
            if not select.select([fd], [], [], remaining)[0]:
                continue
            chunk = os.read(fd, 65536)
            if not chunk:
                code = self.process.wait(timeout=BOOT_TIMEOUT)
                raise AssertionError(
                    f"the desktop exited with {code}\n{self.transcript()}"
                )
            self.buffer.extend(chunk)

    def expect(self, name, timeout=MARKER_TIMEOUT):
        """Read until the named marker, returning its parsed `key=value` fields."""
        deadline = time.monotonic() + timeout
        while True:
            marker = self.read_line(max(1.0, deadline - time.monotonic()))
            if marker.startswith("SMOKE FAILED"):
                raise AssertionError(f"{marker}\n{self.transcript()}")
            head, _, rest = marker.partition(" ")
            if head == name:
                fields = {}
                for token in rest.split():
                    key, sep, value = token.partition("=")
                    if sep:
                        fields[key] = value
                return fields
            if time.monotonic() > deadline:
                raise AssertionError(
                    f"the desktop never printed {name}\n{self.transcript()}"
                )

    def transcript(self):
        body = "\n".join(self.lines[-60:])
        errors = self.log_path.read_text(errors="replace")
        return f"--- desktop stdout ---\n{body}\n--- desktop stderr ---\n{errors}"

    def wait(self, timeout=MARKER_TIMEOUT):
        return self.process.wait(timeout=timeout)

    def stop(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait(timeout=BOOT_TIMEOUT)


class McpStdio:
    """An independent `server --stdio` process: a real external agent."""

    def __init__(self, db, log_path):
        self.process = subprocess.Popen(
            [
                str(SERVER_BIN),
                "--stdio",
                "--db",
                str(db),
                "--subject",
                "agent-stdio",
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=log_path.open("wb"),
        )
        self.buffer = bytearray()
        self.next_id = 1

    def send(self, method, params=None, request_id=None):
        frame = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            frame["params"] = params
        if request_id is not None:
            frame["id"] = request_id
        self.process.stdin.write(json.dumps(frame).encode() + b"\n")
        self.process.stdin.flush()

    def result(self, request_id, timeout=BOOT_TIMEOUT):
        deadline = time.monotonic() + timeout
        fd = self.process.stdout.fileno()
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([fd], [], [], remaining)[0], (
                f"the STDIO agent never answered request {request_id}"
            )
            chunk = os.read(fd, 4096)
            assert chunk, "the STDIO agent closed before answering"
            self.buffer.extend(chunk)
        line, _, self.buffer = self.buffer.partition(b"\n")
        response = json.loads(line)
        assert response.get("id") == request_id, response
        assert "error" not in response, response
        return response["result"]

    def initialize(self):
        self.send(
            "initialize",
            {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "taskdesk-desktop-e2e", "version": "1"},
            },
            request_id=self.next_id,
        )
        self.result(self.next_id)
        self.next_id += 1
        self.send("notifications/initialized")

    def update(self, task_id, expected_revision, key, **fields):
        arguments = {
            "id": task_id,
            "expected_revision": expected_revision,
            "status": "blocked",
            "priority": 4,
            "needs_review": False,
            **fields,
        }
        request_id = self.next_id
        self.next_id += 1
        self.send(
            "tools/call",
            {
                "name": "tasks_update",
                "arguments": arguments,
                "_meta": {"idempotencyKey": key},
            },
            request_id=request_id,
        )
        result = self.result(request_id)
        assert result["isError"] is False, result
        return result["structuredContent"]

    def stop(self):
        if self.process.poll() is None:
            try:
                self.process.stdin.close()
                self.process.wait(timeout=BOOT_TIMEOUT)
            except (OSError, subprocess.TimeoutExpired):
                self.process.kill()
                self.process.wait(timeout=BOOT_TIMEOUT)


# -- SQLite assertions --------------------------------------------------------


def sql(db):
    return closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True))


def task_row(db, task_id):
    with sql(db) as connection:
        return connection.execute(
            "SELECT title, status, priority, needs_review, revision, updated_by"
            " FROM tasks WHERE id = ?",
            (task_id,),
        ).fetchone()


def receipts_for(db, key):
    with sql(db) as connection:
        return connection.execute(
            "SELECT tenant, subject, op_name, status, payload_json"
            " FROM idempotency_receipts WHERE idem_key = ?",
            (key.encode(),),
        ).fetchall()


def assert_no_audit_plaintext(db):
    """The write-only note must not be on disk, in any of the three files."""
    for suffix in ("", "-wal", "-shm"):
        path = db.with_name(db.name + suffix)
        try:
            raw = path.read_bytes()
        except FileNotFoundError:
            continue
        assert AUDIT_MARKER not in raw, f"the audit note leaked into {path}"


# -- the run -------------------------------------------------------------------


def run(tmp):
    db = tmp / "taskdesk.db"
    http = Http(db, tmp / "http-1.log")
    proxy = Proxy(http.port, tmp / "proxy.log")
    desktop = Desktop(proxy.base_url, db, tmp / "desktop.log")
    stdio = None
    second_http = None
    checks = []
    try:
        desktop.expect("START")

        # (1) First screen plus a live change stream.
        ready = desktop.expect("READY")
        assert int(ready["tasks"]) >= 3, ready
        desktop.expect("SSE_OPEN")
        checks.append(
            f"1. first screen loaded {ready['tasks']} seeded tasks and the SSE stream reached Open"
        )

        # (2) All five controls, and a write-only note that reaches the request
        #     but neither the draft snapshot nor the database.
        desktop.expect("AUDIT_STAGED_ONLY")
        created = desktop.expect("CREATED")
        task_id = created["id"]
        row = task_row(db, task_id)
        assert row is not None, f"{task_id} is not in the database"
        assert row[0] == "全控件新建任务 Native", row
        assert (row[1], row[2], row[3]) == ("in_progress", 2, 1), row
        assert_no_audit_plaintext(db)
        with sql(db) as connection:
            columns = connection.execute("PRAGMA table_xinfo(tasks)").fetchall()
            assert columns and all(
                column[1].casefold() != "audit_note" for column in columns
            ), columns
            payloads = connection.execute(
                "SELECT payload_json FROM idempotency_receipts"
            ).fetchall()
        for (payload,) in payloads:
            assert "audit_note" not in payload, payload
        checks.append(
            f"2. all five controls created {task_id} (status={row[1]} priority={row[2]}"
            " needs_review=1); tasks has no audit_note column and the note is"
            " absent from the snapshot, receipts and SQLite files"
        )

        # (3) The cross-field 422 reaches the accessibility tree.
        validation = desktop.expect("VALIDATION_422")
        assert validation["pointers"] == "/needs_review", validation
        nbax = desktop.expect("NBAX_OK")
        assert nbax["pointer"] == "/needs_review", nbax
        assert int(nbax["invalid"]) >= 1 and int(nbax["error_nodes"]) >= 1, nbax
        checks.append(
            "3. status=done with needs_review=true was refused with task.validation"
            f" and NBAX v5 published {nbax['invalid']} invalid control(s) and"
            f" {nbax['error_nodes']} ErrorMessage node(s) on /needs_review"
        )

        # (4) An independent OS process writes the same file; the change has to
        #     reach the desktop's SSE link inside the budget, without touching
        #     the dirty draft.
        awaiting = desktop.expect("AWAIT_STDIO")
        assert awaiting["task"] == task_id, awaiting
        stdio = McpStdio(db, tmp / "stdio.log")
        stdio.initialize()
        assert stdio.process.pid != http.process.pid
        started = time.monotonic()
        updated = stdio.update(
            task_id,
            int(awaiting["rev"]),
            "e2e-stdio-1",
            title="Agent STDIO 改写",
        )
        assert updated["updated_by"] == "agent-stdio", updated
        # Measured to STDIO_SEEN, not to the raw frame: the requirement is that
        # the change reaches the desktop *and* refreshes the list inside the
        # budget. STDIO_SEEN is also the only marker the desktop guards with
        # "the watermark moved", so a stale frame cannot satisfy it.
        stdio_seen = desktop.expect("STDIO_SEEN", timeout=SSE_BUDGET + 8.0)
        latency = time.monotonic() - started
        assert stdio_seen["actor"] == "agent-stdio", stdio_seen
        assert int(stdio_seen["rev"]) == updated["revision"], stdio_seen
        assert latency <= SSE_BUDGET, f"the change took {latency:.3f}s to arrive"
        frames = [
            line
            for line in desktop.lines
            if "SSE_CHANGED" in line and "by agent-stdio" in line
        ]
        assert frames, f"no changed frame named agent-stdio\n{desktop.transcript()}"
        checks.append(
            f"4. an independent `server --stdio` process (pid {stdio.process.pid})"
            f" wrote r{updated['revision']} and the desktop saw it over SSE in"
            f" {latency:.3f}s, while the dirty draft kept its baseline and its text"
        )

        # (5) A real 409 over a stale draft, resolved by keeping it.
        snapshot = desktop.expect("CONFLICT_SNAPSHOT")
        assert int(snapshot["fields"]) >= 4, snapshot
        resolved = desktop.expect("CONFLICT_RESOLVED")
        row = task_row(db, task_id)
        assert row[0] == HUMAN_TITLE, row
        assert row[4] == int(resolved["rev"]), (row, resolved)
        assert row[4] > updated["revision"], row
        checks.append(
            f"5. a real 409 produced a {snapshot['fields']}-field snapshot at"
            f" r{snapshot['rev']}; Keep Local Draft re-based and committed"
            f" r{row[4]} with the Chinese title intact on disk"
        )

        # (6) A write that lands and whose reply is cut, then SIGKILL, restart,
        #     a write by another subject, and a replay under the frozen key.
        desktop.expect("ARMED_DROP")
        frozen = desktop.expect("AWAIT_RESTART")
        frozen_key = frozen["key"]
        assert proxy.state()["dropped"] == 1, proxy.state()
        lost_row = task_row(db, task_id)
        assert lost_row[0] == REPLAY_TITLE, lost_row
        lost_revision = lost_row[4]
        assert lost_revision == row[4] + 1, (lost_row, row)
        landed = receipts_for(db, frozen_key)
        assert len(landed) == 1, landed
        assert landed[0][1] == "human-alice" and landed[0][3] == "ok", landed

        http.kill()
        assert http.process.returncode == -signal.SIGKILL, http.process.returncode
        second_http = Http(db, tmp / "http-2.log")
        # A second writer moves the row past the lost write, so a replayed
        # receipt that overwrote the cache would be visible as a regression
        # rather than as a harmless no-op.
        bump = stdio.update(
            task_id,
            lost_revision,
            "e2e-stdio-bump",
            title="Agent bump after restart",
        )
        assert bump["revision"] == lost_revision + 1, bump
        proxy.admin("POST", "/__upstream", f"127.0.0.1:{second_http.port}")
        proxy.admin("POST", "/__open_gate")
        desktop.expect("GATE_OPEN")
        restarted = desktop.expect("RESTARTED")
        replayed = desktop.expect("REPLAYED")
        assert replayed["key"] == frozen_key, replayed
        assert int(replayed["receipt_rev"]) == lost_revision, (replayed, lost_revision)
        assert int(replayed["cache_rev"]) > int(replayed["receipt_rev"]), replayed
        after = receipts_for(db, frozen_key)
        assert len(after) == 1, f"the replay wrote a second receipt: {after}"
        assert after == landed, (after, landed)
        with sql(db) as connection:
            duplicates = connection.execute(
                "SELECT COUNT(*) FROM tasks WHERE title = ?", (REPLAY_TITLE,)
            ).fetchone()[0]
            rows = connection.execute(
                "SELECT COUNT(*) FROM tasks WHERE id = ?", (task_id,)
            ).fetchone()[0]
            updates = connection.execute(
                "SELECT revision, actor FROM change_log"
                " WHERE task_id = ? AND kind = 'updated' AND revision >= ?"
                " ORDER BY seq",
                (task_id, lost_revision),
            ).fetchall()
        assert duplicates == 0, "the replay wrote the lost task a second time"
        assert rows == 1, rows
        assert updates == [
            (lost_revision, "human-alice"),
            (bump["revision"], "agent-stdio"),
        ], updates
        checks.append(
            f"6. the proxy cut one committed reply (r{lost_revision}); the desktop froze"
            f" key {frozen_key}, survived a SIGKILL and restart, and replayed that"
            f" key to the same stored receipt (r{replayed['receipt_rev']}) while the"
            f" live cache stayed at r{replayed['cache_rev']}; one receipt and one"
            " change_log entry for the lost write"
        )
        assert restarted["cache_rev"] == str(bump["revision"]), restarted

        # (7) Two-step confirmation, then a real delete.
        deleted = desktop.expect("DELETED")
        assert deleted["id"] == task_id, deleted
        desktop.expect("TASKDESK_SMOKE_PASS")
        code = desktop.wait(timeout=BOOT_TIMEOUT)
        assert code == 0, f"the desktop exited with {code}\n{desktop.transcript()}"
        assert task_row(db, task_id) is None, "the task is still in the database"
        with sql(db) as connection:
            kinds = connection.execute(
                "SELECT kind, actor FROM change_log WHERE task_id = ? ORDER BY seq",
                (task_id,),
            ).fetchall()
        assert kinds[0] == ("created", "human-alice"), kinds
        assert kinds[-1] == ("deleted", "human-alice"), kinds
        assert [actor for _, actor in kinds].count("agent-stdio") == 2, kinds
        assert_no_audit_plaintext(db)
        checks.append(
            f"7. two-step confirmation deleted {task_id} from SQLite; its change_log"
            f" reads {' -> '.join(kind for kind, _ in kinds)} across both subjects"
        )
        return checks
    except Exception:
        print(desktop.transcript(), file=sys.stderr)
        for label, path in [
            ("proxy", tmp / "proxy.log"),
            ("http-1", tmp / "http-1.log"),
            ("http-2", tmp / "http-2.log"),
        ]:
            if path.is_file():
                print(f"--- {label} ---", file=sys.stderr)
                print(path.read_text(errors="replace")[-4000:], file=sys.stderr)
        raise
    finally:
        desktop.stop()
        if stdio is not None:
            stdio.stop()
        proxy.stop()
        http.stop()
        if second_http is not None:
            second_http.stop()


def check_signed_bundle():
    """`run.sh --bundle-only` must produce a bundle macOS accepts.

    An unsigned bundle gets a new code identity on every rebuild, so the
    keychain, TCC and the accessibility APIs re-ask for permission each time and
    nothing the tester granted survives to the next run.
    """
    subprocess.run(
        ["bash", str(ROOT / "scripts/run.sh"), "--bundle-only"],
        check=True,
        capture_output=True,
        text=True,
    )
    bundle = ROOT / "_build/macos/TaskDesk.app"
    assert bundle.is_dir(), bundle
    subprocess.run(
        ["codesign", "--verify", "--deep", "--strict", str(bundle)],
        check=True,
        capture_output=True,
        text=True,
    )
    shown = subprocess.run(
        ["codesign", "--display", "--verbose=2", str(bundle)],
        check=True,
        capture_output=True,
        text=True,
    )
    blob = shown.stdout + shown.stderr
    assert "Identifier=dev.z23cc.taskdesk" in blob, blob
    return "8. run.sh --bundle-only signs TaskDesk.app and codesign --verify --deep --strict accepts it"


def check_trailing_slash_origin():
    """`--url http://host:port/` must behave exactly like the bare origin.

    Both the REST transport and the SSE link join by plain concatenation, so an
    un-normalized trailing slash asks for `//tasks` and `//events`: every read
    404s and the stream reconnects forever while the badge only says
    "Reconnecting".
    """
    with tempfile.TemporaryDirectory(prefix="taskdesk-slash-") as directory:
        tmp = Path(directory)
        http = Http(tmp / "slash.db", tmp / "slash-http.log")
        try:
            desktop = Desktop(
                f"http://127.0.0.1:{http.port}/",
                tmp / "slash.db",
                tmp / "slash-desktop.log",
                harness=False,
            )
            try:
                desktop.expect("SSE_OPEN", timeout=MARKER_TIMEOUT)
                desktop.expect("TASKDESK_SMOKE_PASS", timeout=MARKER_TIMEOUT)
            finally:
                desktop.stop()
        finally:
            http.stop()
    return "9. --url with a trailing slash still reaches the stream and passes the smoke run"


def server_pids():
    """PIDs of every `server --http` process on this machine.

    Compared as a before/after set rather than asserted empty: a tester may have
    `run.sh` open while this script runs, and failing the acceptance gate for
    somebody else's window would make the gate useless.
    """
    found = subprocess.run(
        ["pgrep", "-f", "taskdesk_server/cmd/main"],
        capture_output=True,
        text=True,
    )
    if found.returncode != 0:
        return set()
    return {int(line) for line in found.stdout.split()}


def check_quoted_mcp_command():
    """The printed STDIO MCP line must parse back to the exact paths.

    The command is copied for a human to paste into a shell, so a path is shell
    source: a space silently makes `--db` a different, shorter file and a `;` or
    a backtick runs whatever follows.
    """
    before = server_pids()
    with tempfile.TemporaryDirectory(prefix="taskdesk-quote-") as directory:
        hostile = Path(directory) / "a b'c"
        hostile.mkdir()
        db = hostile / "smoke.db"
        done = subprocess.run(
            ["bash", str(ROOT / "scripts/run.sh"), "--smoke", "--db", str(db)],
            check=True,
            capture_output=True,
            text=True,
            timeout=600,
        )
        blob = done.stdout + done.stderr
        assert "TASKDESK_SMOKE_PASS" in blob, blob[-4000:]
        printed = [
            line.split("STDIO MCP:", 1)[1].strip()
            for line in blob.splitlines()
            if "STDIO MCP:" in line
        ]
        assert printed, blob[-4000:]
        # Parsed the way a POSIX shell would, which is the only test that matters.
        argv = shlex.split(printed[0])
        assert argv[0] == str(SERVER_BIN), argv
        assert argv[1:3] == ["--stdio", "--db"], argv
        assert argv[3] == str(db), (argv[3], str(db))
        assert argv[4:] == ["--subject", "agent-stdio"], argv
    leaked = server_pids() - before
    assert not leaked, f"run.sh --smoke left servers behind: {sorted(leaked)}"
    return "10. the STDIO MCP command survives a path with a space and a quote, and run.sh --smoke leaks no server"


def check_sigterm_takes_everything_down():
    """A signalled `run.sh` must take its server with it and exit 143.

    `exec`ing the app discards the traps, and running it in the foreground is no
    better: bash runs no trap while it waits on a foreground child, so a
    `SIGTERM` is held until the app exits on its own -- which for a GUI app means
    never. Either way launchd adopts the server and it keeps holding the
    database. `--harness` is used because it parks the smoke run at
    `AWAIT_STDIO`, which guarantees the app is still alive when the signal
    arrives; interactive and smoke share the same `& APP_PID; wait` path.
    """
    before = server_pids()
    with tempfile.TemporaryDirectory(prefix="taskdesk-term-") as directory:
        log = Path(directory) / "term.log"
        with log.open("wb") as sink:
            run = subprocess.Popen(
                [
                    "bash",
                    str(ROOT / "scripts/run.sh"),
                    "--smoke",
                    "--harness",
                    "--db",
                    str(Path(directory) / "term.db"),
                ],
                stdin=subprocess.DEVNULL,
                stdout=sink,
                stderr=subprocess.STDOUT,
            )
            try:
                deadline = time.monotonic() + MARKER_TIMEOUT
                while time.monotonic() < deadline:
                    if "TaskDesk on http" in log.read_text(errors="replace"):
                        break
                    if run.poll() is not None:
                        raise RuntimeError(
                            f"run.sh exited early with {run.returncode}:\n"
                            f"{log.read_text(errors='replace')[-4000:]}"
                        )
                    time.sleep(0.05)
                else:
                    raise RuntimeError("run.sh never reported its server")
                run.send_signal(signal.SIGTERM)
                started = time.monotonic()
                code = run.wait(timeout=30)
                elapsed = time.monotonic() - started
            finally:
                if run.poll() is None:
                    run.kill()
                    run.wait(timeout=BOOT_TIMEOUT)
    assert code == 143, f"run.sh exited {code}, not 143 (SIGTERM)"
    leaked = server_pids() - before
    assert not leaked, f"SIGTERM left servers behind: {sorted(leaked)}"
    return (
        f"11. SIGTERM brought run.sh down in {elapsed:.2f}s with exit 143 and no "
        "orphaned server"
    )


def main():
    build()
    with tempfile.TemporaryDirectory(prefix="taskdesk-desktop-e2e-") as directory:
        checks = run(Path(directory))
    checks.append(check_signed_bundle())
    checks.append(check_trailing_slash_origin())
    checks.append(check_quoted_mcp_command())
    checks.append(check_sigterm_takes_everything_down())
    for line in checks:
        print(f"PASS {line}")
    print(f"PASS all {len(checks)} desktop acceptance checks against real processes")


if __name__ == "__main__":
    main()
