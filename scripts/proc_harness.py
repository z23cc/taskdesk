"""Child-process ownership and deadlines for verification scripts (Python, POSIX only).

Byte-identical copies live in nativebit/scripts and taskdesk/scripts; proc_harness.mjs is the
Node twin with the same structure and names. The module keeps these invariants:

1. Ownership is per process group. Every child starts its own group and is registered before
   `spawn` returns; SIGINT/SIGTERM/SIGHUP arriving between fork and registration are deferred
   until registration is done. A child is released only once its group has no live member
   (zombies awaiting their parent do not count), never merely because the leader exited.
   Harnesses are created and spawn on the main thread only, where the signal handlers run. Once
   `reap_all` starts, the harness refuses new children and cleanups.
2. Every wait takes a budget in seconds or a shared `Deadline`, uses only the time left on it,
   checks it before reporting success and never extends it.
3. Cleanup is bounded: SIGTERM to each group, a grace period of real sleeps, SIGKILL, a bounded
   wait for the output pipes to close, then the pipes are detached and the failure is raised.
4. SIGINT, SIGTERM and SIGHUP kill every owned group and exit with 128 + signal number, even
   when the script had its own handler; normal and abnormal interpreter exit kill whatever is
   still owned.
5. Lines are bytes up to a newline. Bytes left without a newline at EOF are not a line; read them
   with `stdout_remainder()`. Callers choose how to decode.
6. EPERM from killpg means "group empty" only when listing the group finds no live member;
   otherwise it is raised as `HarnessSignalError`. A listing that cannot read a process (other
   than one that is gone) is an error, and one group failing to probe never stops the others.
7. POSIX only: importing on Windows fails.
8. Fault injection (NB_HARNESS_FAULT) is off unless the variable is set.
9. Piped stdout/stderr are always drained by a reader thread, so a child never blocks on a full
   pipe nobody reads; `stdout_limit`/`stderr_limit` keep only the tail of the text captures.
   Cleanup discards stdin bytes a full pipe cannot take instead of blocking on them.

Runs on Python 3.9 and later.
"""

from __future__ import annotations

import os

if os.name != "posix":
    raise ImportError("proc_harness supports POSIX hosts only (macOS and Linux)")

import atexit
import collections
import contextlib
import re
import selectors
import signal
import subprocess
import sys
import threading
import time
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any

GRACE_S = 2.0
KILL_WAIT_S = 2.0
PIPE_WAIT_S = 1.0
POLL_S = 0.02
TERMINATING_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


class HarnessTimeoutError(TimeoutError):
    """An operation ran out of its budget."""

    def __init__(self, operation: str, timeout_s: float, detail: str = "") -> None:
        self.operation = operation
        self.timeout_s = timeout_s
        self.detail = detail
        base = f"{operation} timed out after {timeout_s:g} s"
        super().__init__(f"{base}\n{detail}" if detail else base)


class HarnessSignalError(OSError):
    """A process group with live members refused a signal."""


class HarnessCleanupError(RuntimeError):
    """Cleanup could not confirm that every owned process and pipe is gone."""

    def __init__(self, problems: list[str]) -> None:
        self.problems = problems
        super().__init__("cleanup failed:\n" + "\n".join(f"  - {p}" for p in problems))


class HarnessFaultError(RuntimeError):
    """Raised where NB_HARNESS_FAULT injects a failure."""

    def __init__(self, fault: str, context: str) -> None:
        self.fault = fault
        super().__init__(f"injected harness fault ({fault}): {context}")


def _parse_fault(raw: str) -> tuple[str, str] | None:
    if not raw:
        return None
    kind, _, target = raw.partition(":")
    return kind, target


_FAULT = _parse_fault(os.environ.get("NB_HARNESS_FAULT", ""))


class Deadline:
    """An absolute monotonic deadline shared by every wait of one operation."""

    def __init__(self, operation: str, timeout_s: float) -> None:
        if not timeout_s >= 0:
            raise ValueError(f"{operation}: timeout must be >= 0, got {timeout_s!r}")
        self.operation = operation
        self.timeout_s = timeout_s
        self._end = time.monotonic() + timeout_s
        if _FAULT is not None and _FAULT[0] == "timeout" and _FAULT[1] in operation:
            raise HarnessTimeoutError(operation, timeout_s, "injected timeout fault")

    @classmethod
    def of(cls, operation: str, budget: float | Deadline) -> Deadline:
        return budget if isinstance(budget, Deadline) else cls(operation, budget)

    def remaining(self) -> float:
        return max(0.0, self._end - time.monotonic())

    def expired(self) -> bool:
        return time.monotonic() >= self._end

    def error(self, operation: str | None = None, detail: str = "") -> HarnessTimeoutError:
        return HarnessTimeoutError(operation or self.operation, self.timeout_s, detail)

    def check(self, detail: str = "", operation: str | None = None) -> None:
        if self.expired():
            raise self.error(operation, detail)


def wait_until(
    operation: str,
    budget: float | Deadline,
    predicate: Callable[[Deadline], Any],
    *,
    interval: float = POLL_S,
    on_timeout: Callable[[], str] | None = None,
) -> Any:
    """Call `predicate(deadline)` until it returns a truthy value before the deadline.

    A predicate that blocks must bound itself by `deadline.remaining()`; a truthy value that
    arrives after the deadline is still a timeout. `on_timeout` must not block.
    """
    deadline = Deadline.of(operation, budget)
    while True:
        value = None if deadline.expired() else predicate(deadline)
        if deadline.expired():
            raise deadline.error(operation, on_timeout() if on_timeout is not None else "")
        if value:
            return value
        time.sleep(min(interval, deadline.remaining()))


# -- process groups -------------------------------------------------------------------------


def _live_members(pgid: int) -> list[int]:
    """PIDs in process group `pgid` that are not zombies; raises if the group cannot be read."""
    live = []
    if sys.platform.startswith("linux"):
        try:
            entries = os.listdir("/proc")
        except OSError as exc:
            raise HarnessSignalError(f"cannot list process group {pgid}: {exc}") from None
        for entry in entries:
            if not entry.isdigit():
                continue
            try:
                with open(f"/proc/{entry}/stat", "rb") as handle:
                    stat = handle.read()
            except (FileNotFoundError, ProcessLookupError):
                continue
            except OSError as exc:
                # Only a process that is gone may be skipped; anything else could hide a live member.
                raise HarnessSignalError(f"cannot list process group {pgid}: {exc}") from None
            # The command name may contain spaces and parentheses; fields resume after the last ')'.
            fields = stat[stat.rfind(b")") + 2 :].split()
            if int(fields[2]) == pgid and fields[0] not in (b"Z", b"X"):
                live.append(int(entry))
        return live
    try:
        listing = subprocess.run(
            ["ps", "-A", "-o", "pid=,pgid=,stat="],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5, check=True,
        ).stdout
    except (OSError, subprocess.SubprocessError) as exc:
        raise HarnessSignalError(f"cannot list process group {pgid}: {exc}") from None
    for row in listing.splitlines():
        parts = row.split()
        if len(parts) >= 3 and int(parts[1]) == pgid and not parts[2].startswith("Z"):
            live.append(int(parts[0]))
    return live


def group_alive(pgid: int) -> bool:
    """True while process group `pgid` has a member that is not a zombie."""
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return bool(_live_members(pgid))
    if sys.platform == "darwin":
        # XNU's killpg1 skips zombies, so success means a live member answered.
        return True
    return bool(_live_members(pgid))


def signal_process_group(pgid: int, sig: int) -> bool:
    """Send `sig` to group `pgid`. False if the group has no live member left.

    XNU answers EPERM for a group that holds only zombies; a sandbox that denies signals also
    answers EPERM while members are alive. Listing the group tells the two apart.
    """
    if not pgid or pgid <= 0:
        raise ValueError(f"invalid process group {pgid!r}")
    try:
        os.killpg(pgid, sig)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        try:
            live = _live_members(pgid)
        except HarnessSignalError as listing:
            raise HarnessSignalError(f"cannot signal process group {pgid} (EPERM) and {listing}") from None
        if live:
            raise HarnessSignalError(f"cannot signal process group {pgid} (EPERM; live members {live})") from None
        return False


# -- signals and process exit -----------------------------------------------------------------

_harnesses: set[ProcessHarness] = set()
_handlers_installed = False
_spawn_depth = 0
_deferred_signals: list[int] = []


def _kill_owned_groups() -> None:
    for harness in list(_harnesses):
        for child in list(harness.children):
            if not child.gone:
                try:
                    os.killpg(child.pgid, signal.SIGKILL)
                except OSError:
                    pass


def _on_signal(signum: int, frame: Any) -> None:
    if _spawn_depth:
        _deferred_signals.append(signum)
        return
    # Exits even when the script had its own handler: the owned groups are already dead, so
    # carrying on would only report results from killed children.
    _kill_owned_groups()
    raise SystemExit(128 + signum)


@contextlib.contextmanager
def _signals_deferred() -> Iterator[None]:
    global _spawn_depth
    _spawn_depth += 1
    try:
        yield
    finally:
        _spawn_depth -= 1
        if not _spawn_depth and _deferred_signals:
            signum = _deferred_signals[0]
            _deferred_signals.clear()
            _on_signal(signum, None)


def _require_main_thread(what: str) -> None:
    # Python runs signal handlers on the main thread only, so a harness elsewhere could not defer
    # a signal during spawn nor exit the process.
    if threading.current_thread() is not threading.main_thread():
        raise RuntimeError(f"proc_harness: {what} must run on the main thread")


def _install_handlers() -> None:
    global _handlers_installed
    if _handlers_installed:
        return
    atexit.register(_kill_owned_groups)
    for sig in TERMINATING_SIGNALS:
        if signal.getsignal(sig) is not signal.SIG_IGN:
            signal.signal(sig, _on_signal)
    _handlers_installed = True


def _add_note(exc: BaseException, note: str) -> None:
    if hasattr(exc, "add_note"):
        exc.add_note(note)
    else:  # Python < 3.11: keep the primary error and print the note beside it.
        print(note, file=sys.stderr)


# -- owned processes ----------------------------------------------------------------------------


class _Capture:
    """Text capture of one stream, keeping at most `limit` trailing bytes."""

    def __init__(self, limit: int | None) -> None:
        self.limit = limit
        self.data = bytearray()
        self.eof = False

    def append(self, chunk: bytes) -> None:
        self.data += chunk
        if self.limit is not None and len(self.data) > self.limit:
            del self.data[: len(self.data) - self.limit]


class ManagedProcess:
    """A child owned by a ProcessHarness, leading its own process group."""

    def __init__(
        self,
        harness: ProcessHarness,
        label: str,
        argv: list[str],
        *,
        cwd: str | Path | None = None,
        env: dict[str, str] | None = None,
        stdin: Any = subprocess.DEVNULL,
        stdout: Any = subprocess.PIPE,
        stderr: Any = subprocess.PIPE,
        stdout_log_path: str | Path | None = None,
        stderr_log_path: str | Path | None = None,
        stdout_limit: int | None = None,
        stderr_limit: int | None = None,
    ) -> None:
        self.harness = harness
        self.label = label
        self.argv = [str(a) for a in argv]
        self.stdout_log_path = Path(stdout_log_path) if stdout_log_path is not None else None
        self.stderr_log_path = Path(stderr_log_path) if stderr_log_path is not None else None
        self.gone = False
        self._files: list[Any] = []
        self._cond = threading.Condition()
        self._lines: collections.deque[bytes] = collections.deque()
        self._partial = bytearray()
        self._out = _Capture(stdout_limit)
        self._err = _Capture(stderr_limit)
        self._reader: threading.Thread | None = None
        self._wake: tuple[int, int] | None = None
        if self.stdout_log_path is not None:
            stdout = self._own(self.stdout_log_path.open("wb"))
        if self.stderr_log_path is not None:
            stderr = self._own(self.stderr_log_path.open("wb"))
        try:
            self.process = subprocess.Popen(
                self.argv, cwd=cwd, env=env, stdin=stdin, stdout=stdout, stderr=stderr,
                start_new_session=True,
            )
        except BaseException:
            self._close_files()
            raise
        self.pid = self.pgid = self.process.pid
        harness._register(self)
        self._out.eof = self.process.stdout is None
        self._err.eof = self.process.stderr is None
        if self.process.stdout is not None or self.process.stderr is not None:
            self._wake = os.pipe()
            self._reader = threading.Thread(target=self._pump, name=f"proc_harness {label}", daemon=True)
            self._reader.start()

    def _own(self, handle: Any) -> Any:
        self._files.append(handle)
        return handle

    def _close_files(self) -> None:
        for handle in self._files:
            with contextlib.suppress(OSError):
                handle.close()
        self._files.clear()

    def _pump(self) -> None:
        assert self._wake is not None
        streams = {}
        with selectors.DefaultSelector() as selector:
            for stream, capture in ((self.process.stdout, self._out), (self.process.stderr, self._err)):
                if stream is not None:
                    streams[stream.fileno()] = capture
                    selector.register(stream.fileno(), selectors.EVENT_READ)
            selector.register(self._wake[0], selectors.EVENT_READ)
            while streams:
                for key, _ in selector.select():
                    if key.fd == self._wake[0]:
                        return
                    try:
                        chunk = os.read(key.fd, 65536)
                    except OSError:
                        chunk = b""
                    capture = streams[key.fd]
                    with self._cond:
                        if not chunk:
                            capture.eof = True
                            selector.unregister(key.fd)
                            del streams[key.fd]
                        else:
                            capture.append(chunk)
                            if capture is self._out:
                                self._split_lines(chunk)
                        self._cond.notify_all()

    def _split_lines(self, chunk: bytes) -> None:
        self._partial += chunk
        while (at := self._partial.find(b"\n")) >= 0:
            line = bytes(self._partial[:at])
            del self._partial[: at + 1]
            self._lines.append(line[:-1] if line.endswith(b"\r") else line)

    # -- observation ------------------------------------------------------------------------

    @property
    def returncode(self) -> int | None:
        return self.process.returncode

    def poll(self) -> int | None:
        return self.process.poll()

    @property
    def out_bytes(self) -> bytes:
        with self._cond:
            return bytes(self._out.data)

    @property
    def err_bytes(self) -> bytes:
        with self._cond:
            return bytes(self._err.data)

    @property
    def out(self) -> str:
        return self.out_bytes.decode("utf-8", "replace")

    @property
    def err(self) -> str:
        return self.err_bytes.decode("utf-8", "replace")

    def read_stdout_log(self) -> str:
        path = self.stdout_log_path
        return path.read_text(errors="replace") if path is not None and path.is_file() else ""

    def read_stderr_log(self) -> str:
        path = self.stderr_log_path
        return path.read_text(errors="replace") if path is not None and path.is_file() else ""

    def tail(self, limit: int = 2000) -> str:
        out = self.out or self.read_stdout_log()
        err = self.err or self.read_stderr_log()
        return f"--- {self.label} stdout ---\n{out[-limit:]}\n--- {self.label} stderr ---\n{err[-limit:]}"

    # -- waits --------------------------------------------------------------------------------

    def read_line_bytes(self, operation: str, budget: float | Deadline) -> bytes | None:
        """The next newline-terminated stdout line without its newline; None at EOF."""
        deadline = Deadline.of(operation, budget)
        if self.process.stdout is None:
            raise RuntimeError(f"{self.label} has no piped stdout for {operation}")
        with self._cond:
            while True:
                if deadline.expired():
                    raise deadline.error(operation, self.tail())
                if self._lines:
                    return self._lines.popleft()
                if self._out.eof:
                    return None
                self._cond.wait(deadline.remaining())

    def read_line(self, operation: str, budget: float | Deadline, *, errors: str = "strict") -> str | None:
        raw = self.read_line_bytes(operation, budget)
        return None if raw is None else raw.decode("utf-8", errors)

    def stdout_remainder(self) -> bytes | None:
        """Bytes after the last newline once stdout reached EOF; None while it is still open."""
        with self._cond:
            return bytes(self._partial) if self._out.eof else None

    def wait_for_output(
        self, operation: str, pattern: str | re.Pattern[str], budget: float | Deadline, *, stream: str = "err"
    ) -> re.Match[str]:
        """Wait until the captured text of `stream` ("out" or "err") matches `pattern`."""
        compiled = re.compile(pattern, re.MULTILINE) if isinstance(pattern, str) else pattern
        capture = self._out if stream == "out" else self._err
        deadline = Deadline.of(operation, budget)
        with self._cond:
            while True:
                if deadline.expired():
                    raise deadline.error(operation, self.tail())
                match = compiled.search(capture.data.decode("utf-8", "replace"))
                if match:
                    return match
                if capture.eof and self.process.poll() is not None:
                    raise RuntimeError(
                        f"{self.label} exited with {self.process.returncode} during {operation}\n{self.tail()}"
                    )
                self._cond.wait(min(POLL_S * 5, deadline.remaining()))

    def wait_for_log_match(
        self,
        operation: str,
        pattern: str | re.Pattern[str],
        budget: float | Deadline,
        *,
        log_path: str | Path | None = None,
        interval: float = 0.01,
    ) -> re.Match[str]:
        """Wait until a log file written by the child matches `pattern`."""
        compiled = re.compile(pattern, re.MULTILINE) if isinstance(pattern, str) else pattern
        target = Path(log_path) if log_path is not None else self.stderr_log_path or self.stdout_log_path
        if target is None:
            raise RuntimeError(f"{self.label} has no log file for {operation}")

        def text() -> str:
            return target.read_text(errors="replace") if target.is_file() else ""

        def check(_deadline: Deadline) -> re.Match[str] | None:
            match = compiled.search(text())
            if match is None and self.process.poll() is not None:
                raise RuntimeError(
                    f"{self.label} exited with {self.process.returncode} during {operation}:\n{text()[-4000:]}"
                )
            return match

        return wait_until(operation, budget, check, interval=interval, on_timeout=lambda: text()[-4000:])

    def wait_for_exit(self, operation: str, budget: float | Deadline) -> int:
        """Wait for the leader to exit and its piped output to reach EOF; SIGKILL on timeout."""
        deadline = Deadline.of(operation, budget)
        try:
            self.process.wait(timeout=deadline.remaining())
        except subprocess.TimeoutExpired:
            self._kill_quietly()
            raise deadline.error(operation, self.tail()) from None
        with self._cond:
            while not (self._out.eof and self._err.eof):
                if deadline.expired():
                    break
                self._cond.wait(deadline.remaining())
        if deadline.expired():
            self._kill_quietly()
            detail = f"{self.label} exited with {self.process.returncode}"
            if not (self._out.eof and self._err.eof):
                detail += " but another process still holds its output pipes open"
            raise deadline.error(operation, f"{detail}\n{self.tail()}")
        return self.process.returncode

    # -- signals and cleanup ----------------------------------------------------------------

    def send_signal(self, sig: int) -> bool:
        """Send `sig` to the whole group; False once the group has no live member."""
        return False if self.gone else signal_process_group(self.pgid, sig)

    def kill(self, sig: int = signal.SIGKILL, timeout_s: float = KILL_WAIT_S) -> int:
        """Send `sig` to the group and wait (bounded) for the leader to exit."""
        self.send_signal(sig)
        try:
            return self.process.wait(timeout=timeout_s)
        except subprocess.TimeoutExpired:
            raise HarnessCleanupError(
                [f"{self.label} (pid {self.pid}) did not exit within {timeout_s:g} s of signal {sig}"]
            ) from None

    def terminate(self, grace_s: float = GRACE_S) -> None:
        """SIGTERM, grace, SIGKILL and pipe shutdown for this child alone; raises on failure."""
        self.harness._stop([self], grace_s)

    def reap(self, grace_s: float = GRACE_S) -> None:
        self.terminate(grace_s)

    def _kill_quietly(self) -> None:
        with contextlib.suppress(OSError):
            self.send_signal(signal.SIGKILL)

    def _check_gone(self) -> bool:
        if not self.gone and self.process.poll() is not None and not group_alive(self.pgid):
            self.gone = True
        return self.gone

    def _close_io(self, deadline: float) -> str | None:
        """Wait for the reader to see EOF until `deadline`, then detach the pipes."""
        problem = None
        if self._reader is not None and self._wake is not None:
            with self._cond:
                while not (self._out.eof and self._err.eof):
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        problem = (
                            f"{self.label} (pid {self.pid}): its output pipes stayed open after the group "
                            f"exited (held by a process outside the group); detached them"
                        )
                        break
                    self._cond.wait(remaining)
            os.write(self._wake[1], b"x")
            self._reader.join(timeout=1.0)
            for fd in self._wake:
                with contextlib.suppress(OSError):
                    os.close(fd)
            self._wake = None
        stdin = self.process.stdin
        if stdin is not None and not stdin.closed:
            # A process outside the group may hold the read end without reading: closing must not
            # block on flushing bytes the full pipe cannot take, so they are dropped.
            with contextlib.suppress(OSError, ValueError):
                os.set_blocking(stdin.fileno(), False)
        for stream in (stdin, self.process.stdout, self.process.stderr):
            if stream is not None:
                with contextlib.suppress(OSError, ValueError):
                    stream.close()
        self._close_files()
        return problem


class ProcessHarness:
    """Owns every child spawned through it and reaps all of them on any exit path."""

    def __init__(self, name: str = "harness") -> None:
        self.name = name
        self.children: set[ManagedProcess] = set()
        self.cleanups: list[tuple[str, Callable[[], Any]]] = []
        self.spawn_count = 0
        self.closed = False
        _require_main_thread("creating a ProcessHarness")
        _install_handlers()
        _harnesses.add(self)

    def _register(self, child: ManagedProcess) -> None:
        self.children.add(child)

    def _check_open(self, what: str) -> None:
        if self.closed:
            raise RuntimeError(f"{self.name}: {what} after cleanup started")

    def spawn(self, label: str, argv: list[str], **kwargs: Any) -> ManagedProcess:
        _require_main_thread(f"spawn of {label}")
        self._check_open(f"spawn of {label}")
        with _signals_deferred():
            child = ManagedProcess(self, label, argv, **kwargs)
        self.spawn_count += 1
        if _FAULT is not None:
            kind, target = _FAULT
            if kind == "fail_after_spawn" and target in label:
                raise HarnessFaultError(kind, label)
            if kind == "fail_after_n_spawns" and str(self.spawn_count) == target:
                raise HarnessFaultError(kind, f"spawn #{self.spawn_count} ({label})")
        return child

    def on_cleanup(self, label: str, fn: Callable[[], Any]) -> None:
        """Run `fn` before the children are stopped; `fn` must bound its own waits."""
        self._check_open(f"on_cleanup({label})")
        self.cleanups.append((label, fn))

    def _stop(self, children: list[ManagedProcess], grace_s: float) -> None:
        problems: list[str] = []
        refused: dict[ManagedProcess, str] = {}

        # A group that cannot be probed stays live and is reported; it never stops the others.
        def gone(child: ManagedProcess) -> bool:
            try:
                return child._check_gone()
            except HarnessSignalError as exc:
                refused[child] = str(exc)
                return False

        live = [child for child in children if not gone(child)]
        for sig, wait_s in ((signal.SIGTERM, grace_s), (signal.SIGKILL, KILL_WAIT_S)):
            for child in live:
                try:
                    child.send_signal(sig)
                except HarnessSignalError as exc:
                    refused[child] = str(exc)
            end = time.monotonic() + wait_s
            while live:
                live = [child for child in live if not gone(child)]
                remaining = end - time.monotonic()
                if not live or remaining <= 0:
                    break
                time.sleep(min(POLL_S, remaining))
        for child in live:
            problems.append(
                refused.get(child)
                or f"{child.label} (group {child.pgid}) still has live members after SIGKILL"
            )
        pipes_end = time.monotonic() + PIPE_WAIT_S
        for child in children:
            problem = child._close_io(pipes_end)
            if problem:
                problems.append(problem)
            if child.gone:
                self.children.discard(child)
        if problems:
            raise HarnessCleanupError(problems)

    def reap_all(self, *, grace_s: float = GRACE_S) -> None:
        self.closed = True
        problems: list[str] = []
        for label, fn in reversed(self.cleanups):
            try:
                fn()
            except Exception as exc:
                problems.append(f"cleanup {label}: {type(exc).__name__}: {exc}")
        self.cleanups.clear()
        try:
            self._stop(list(self.children), grace_s)
        except HarnessCleanupError as exc:
            problems.extend(exc.problems)
        if not self.children:
            _harnesses.discard(self)
        if problems:
            raise HarnessCleanupError(problems)

    def __enter__(self) -> ProcessHarness:
        return self

    def __exit__(self, exc_type: Any, exc: BaseException | None, tb: Any) -> None:
        try:
            self.reap_all()
        except HarnessCleanupError as cleanup:
            if exc is None:
                raise
            _add_note(exc, str(cleanup))
