"""Shared child-process ownership and per-operation deadline harness (Python).

Kept identical between nativebit/scripts/proc_harness.py and
taskdesk/scripts/proc_harness.py (verified by unit tests).
"""

from __future__ import annotations

import atexit
import os
import re
import select
import signal
import subprocess
import sys
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

IS_WIN = sys.platform == "win32"
IS_DARWIN = sys.platform == "darwin"


class HarnessTimeoutError(TimeoutError):
    """Raised when a harness operation exceeds its deadline."""

    def __init__(self, operation: str, timeout_s: float, detail: str = "") -> None:
        self.operation = operation
        self.timeout_s = timeout_s
        self.detail = detail
        base = f"{operation} timed out after {timeout_s:.3g}s"
        super().__init__(f"{base}\n{detail}" if detail else base)


class HarnessFaultError(RuntimeError):
    """Raised when NB_HARNESS_FAULT injects a failure."""

    def __init__(self, fault: str, context: str = "") -> None:
        self.fault = fault
        msg = f"injected harness fault ({fault}): {context}" if context else f"injected harness fault ({fault})"
        super().__init__(msg)


def _parse_fault_spec() -> tuple[str, str] | None:
    raw = os.environ.get("NB_HARNESS_FAULT", "")
    if not raw:
        return None
    if ":" not in raw:
        return raw, ""
    kind, target = raw.split(":", 1)
    return kind, target


def _maybe_inject_timeout(operation: str, timeout_s: float) -> None:
    fault = _parse_fault_spec()
    if fault is None:
        return
    kind, target = fault
    if kind == "timeout" and (not target or target in operation):
        raise HarnessTimeoutError(operation, timeout_s, "injected timeout fault")


def signal_process_group(pid: int | None, sig: int) -> bool:
    """Signal a child's process group (POSIX) or process (Windows).

    Returns True if at least one live process was signalled, False if gone.
    """
    if not pid or pid <= 0:
        return False
    if IS_WIN:
        try:
            os.kill(pid, sig)
            return True
        except ProcessLookupError:
            return False
    try:
        os.killpg(pid, sig)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        # On macOS (XNU), killpg() returns EPERM when every remaining member
        # of the process group is already a zombie / exiting (it still
        # succeeds if any live descendant remains).
        if IS_DARWIN:
            return False
        raise


def _kill_win_tree(pid: int) -> None:
    try:
        subprocess.run(
            ["taskkill", "/PID", str(pid), "/T", "/F"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except OSError:
        pass


class Deadline:
    """Tracks a monotonic deadline for one named operation."""

    def __init__(self, operation: str, timeout_s: float) -> None:
        self.operation = operation
        self.timeout_s = timeout_s
        self._end = time.monotonic() + timeout_s
        _maybe_inject_timeout(operation, timeout_s)

    def remaining(self) -> float:
        return max(0.0, self._end - time.monotonic())

    def expired(self) -> bool:
        return time.monotonic() >= self._end

    def check(self, detail: str = "") -> None:
        if self.expired():
            raise HarnessTimeoutError(self.operation, self.timeout_s, detail)


def wait_until(
    operation: str,
    timeout_s: float,
    predicate: Callable[[], Any],
    *,
    interval: float = 0.02,
    on_timeout: Callable[[], str] | None = None,
) -> Any:
    deadline = Deadline(operation, timeout_s)
    while True:
        value = predicate()
        if value:
            return value
        if deadline.expired():
            detail = on_timeout() if on_timeout is not None else ""
            raise HarnessTimeoutError(operation, timeout_s, detail)
        time.sleep(min(interval, deadline.remaining()))


_active_harnesses: set[ProcessHarness] = set()
_handlers_installed = False


def _emergency_kill_all() -> None:
    for harness in list(_active_harnesses):
        harness._kill_all_sync()


def _install_process_handlers() -> None:
    global _handlers_installed
    if _handlers_installed:
        return
    _handlers_installed = True
    atexit.register(_emergency_kill_all)

    def _make_handler(exit_code: int):
        def _handler(_signum: int, _frame: Any) -> None:
            _emergency_kill_all()
            raise SystemExit(exit_code)

        return _handler

    for sig, code in ((signal.SIGINT, 130), (signal.SIGTERM, 143)):
        try:
            signal.signal(sig, _make_handler(code))
        except (OSError, ValueError):
            # Ignore when not on the main thread.
            pass


class ManagedProcess:
    """A child process owned by a ProcessHarness, spawned in its own process group."""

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
        stderr_log_path: str | Path | None = None,
        stdout_log_path: str | Path | None = None,
    ) -> None:
        self.harness = harness
        self.label = label
        self.argv = [str(a) for a in argv]
        self._owned_files: list[Any] = []
        self.stderr_log_path = Path(stderr_log_path) if stderr_log_path is not None else None
        self.stdout_log_path = Path(stdout_log_path) if stdout_log_path is not None else None
        self._buffer = bytearray()

        if self.stdout_log_path is not None:
            f = self.stdout_log_path.open("wb")
            self._owned_files.append(f)
            stdout = f
        if self.stderr_log_path is not None:
            f = self.stderr_log_path.open("wb")
            self._owned_files.append(f)
            stderr = f

        popen_kwargs: dict[str, Any] = {
            "cwd": str(cwd) if cwd is not None else None,
            "env": env,
            "stdin": stdin,
            "stdout": stdout,
            "stderr": stderr,
        }
        if IS_WIN:
            popen_kwargs["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
        else:
            popen_kwargs["start_new_session"] = True

        try:
            self.process = subprocess.Popen(self.argv, **popen_kwargs)
        except BaseException:
            self._close_owned_files()
            raise
        self.pid = self.process.pid

    def _close_owned_files(self) -> None:
        for f in self._owned_files:
            try:
                if not f.closed:
                    f.close()
            except OSError:
                pass
        self._owned_files.clear()

    def _close_pipes(self) -> None:
        for stream in (self.process.stdin, self.process.stdout, self.process.stderr):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass

    def poll(self) -> int | None:
        return self.process.poll()

    @property
    def returncode(self) -> int | None:
        return self.process.returncode

    def read_stderr_log(self) -> str:
        if self.stderr_log_path is not None and self.stderr_log_path.is_file():
            return self.stderr_log_path.read_text(errors="replace")
        return ""

    def read_stdout_log(self) -> str:
        if self.stdout_log_path is not None and self.stdout_log_path.is_file():
            return self.stdout_log_path.read_text(errors="replace")
        return ""

    def read_line(self, operation: str, timeout_s: float) -> str | None:
        """Read one newline-terminated UTF-8 line from stdout with a deadline.

        Uses raw os.read + select so buffered reads never hide already-received lines.
        Returns None on EOF.
        """
        deadline = Deadline(operation, timeout_s)
        if self.process.stdout is None:
            raise RuntimeError(f"{self.label} has no piped stdout for {operation}")
        fd = self.process.stdout.fileno()
        while True:
            if b"\n" in self._buffer:
                raw, _, self._buffer = self._buffer.partition(b"\n")
                return raw.decode("utf-8", "replace").rstrip("\r")
            remaining = deadline.remaining()
            if remaining <= 0:
                raise HarnessTimeoutError(operation, timeout_s, self.read_stderr_log()[-2000:])
            ready, _, _ = select.select([fd], [], [], remaining)
            if not ready:
                continue
            chunk = os.read(fd, 65536)
            if not chunk:
                if self._buffer:
                    raw = bytes(self._buffer)
                    self._buffer.clear()
                    return raw.decode("utf-8", "replace").rstrip("\r")
                return None
            self._buffer.extend(chunk)

    def wait_for_log_match(
        self,
        operation: str,
        pattern: str | re.Pattern[str],
        timeout_s: float,
        *,
        log_path: Path | None = None,
        interval: float = 0.01,
    ) -> re.Match[str]:
        compiled = re.compile(pattern, re.MULTILINE) if isinstance(pattern, str) else pattern
        target = log_path or self.stderr_log_path or self.stdout_log_path
        if target is None:
            raise RuntimeError(f"{self.label} has no log_path for {operation}")

        def _check() -> re.Match[str] | None:
            text = target.read_text(errors="replace") if target.is_file() else ""
            match = compiled.search(text)
            if match:
                return match
            if self.process.poll() is not None:
                raise RuntimeError(
                    f"{self.label} exited with {self.process.returncode} during {operation}:\n{text[-4000:]}"
                )
            return None

        return wait_until(
            operation,
            timeout_s,
            _check,
            interval=interval,
            on_timeout=lambda: target.read_text(errors="replace")[-4000:] if target.is_file() else "",
        )

    def wait_for_exit(self, operation: str, timeout_s: float) -> int:
        _maybe_inject_timeout(operation, timeout_s)
        try:
            code = self.process.wait(timeout=timeout_s)
            self.harness._untrack(self)
            return code
        except subprocess.TimeoutExpired:
            self.kill()
            raise HarnessTimeoutError(operation, timeout_s, self.read_stderr_log()[-2000:]) from None

    def kill_sync(self, sig: int = signal.SIGKILL) -> None:
        if IS_WIN:
            if sig == signal.SIGKILL:
                _kill_win_tree(self.pid)
            else:
                signal_process_group(self.pid, sig)
            return
        signal_process_group(self.pid, sig)

    def kill(self, sig: int = signal.SIGKILL) -> None:
        self.kill_sync(sig)
        try:
            self.process.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            if not IS_WIN:
                signal_process_group(self.pid, signal.SIGKILL)
            self.process.kill()
            self.process.wait(timeout=5.0)
        self._close_pipes()
        self._close_owned_files()
        self.harness._untrack(self)

    def terminate(self, grace_s: float = 3.0) -> None:
        if self.process.poll() is None:
            self.kill_sync(signal.SIGTERM)
        elif not IS_WIN:
            signal_process_group(self.pid, signal.SIGTERM)

        deadline = time.monotonic() + grace_s
        while time.monotonic() < deadline:
            self.process.poll()
            if self.process.returncode is not None and (IS_WIN or not signal_process_group(self.pid, 0)):
                self._close_pipes()
                self._close_owned_files()
                self.harness._untrack(self)
                return
            time.sleep(0.025)

        self.kill(signal.SIGKILL)

    def reap(self, grace_s: float = 1.0) -> None:
        self.terminate(grace_s)


class ProcessHarness:
    """Owns all child processes spawned through it and reaps them on any exit."""

    def __init__(self, name: str = "harness") -> None:
        self.name = name
        self.children: set[ManagedProcess] = set()
        self.cleanups: list[tuple[str, Callable[[], Any]]] = []
        self.spawn_count = 0
        _install_process_handlers()
        _active_harnesses.add(self)

    def spawn(self, label: str, argv: list[str], **kwargs: Any) -> ManagedProcess:
        child = ManagedProcess(self, label, argv, **kwargs)
        self.children.add(child)
        self.spawn_count += 1

        fault = _parse_fault_spec()
        if fault is not None:
            kind, target = fault
            if kind == "fail_after_spawn" and (not target or target in label):
                raise HarnessFaultError(kind, label)
            if kind == "fail_after_n_spawns" and self.spawn_count == int(target):
                raise HarnessFaultError(kind, f"spawn #{self.spawn_count} ({label})")
        return child

    def on_cleanup(self, label: str, fn: Callable[[], Any]) -> None:
        self.cleanups.append((label, fn))

    def _untrack(self, child: ManagedProcess) -> None:
        self.children.discard(child)

    def _kill_all_sync(self) -> None:
        for child in list(self.children):
            try:
                child.kill_sync(signal.SIGKILL)
            except OSError:
                pass

    def reap_all(self, *, grace_s: float = 2.0) -> None:
        errors: list[BaseException] = []
        for _label, fn in reversed(self.cleanups):
            try:
                fn()
            except BaseException as exc:
                errors.append(exc)
        self.cleanups.clear()

        for child in list(self.children):
            try:
                child.terminate(grace_s=grace_s)
            except BaseException as exc:
                errors.append(exc)
        _active_harnesses.discard(self)
        if errors:
            raise errors[0]

    def __enter__(self) -> ProcessHarness:
        return self

    def __exit__(self, exc_type: Any, exc_val: Any, exc_tb: Any) -> None:
        try:
            self.reap_all()
        except BaseException:
            if exc_type is None:
                raise
