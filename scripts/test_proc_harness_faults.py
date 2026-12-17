"""Run from the repo root with python3 -m unittest scripts/test_proc_harness_faults.py."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
SERVER = ROOT / "_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe"
DESKTOP = ROOT / "desktop/_build/native/debug/build/z23cc/taskdesk_desktop/taskdesk_desktop.exe"
PROCESS_PATTERN = (
    "taskdesk_server/cmd/main|drop_proxy[.]py|taskdesk_desktop[.]exe|scripts/run[.]sh"
)


def clean_environment():
    env = os.environ.copy()
    for key in ("CLAUDECODE", "AI_AGENT", "NB_HARNESS_FAULT"):
        env.pop(key, None)
    return env


def matching_pids():
    result = subprocess.run(
        ["pgrep", "-f", PROCESS_PATTERN], capture_output=True, text=True, timeout=5
    )
    if result.returncode not in (0, 1):
        raise AssertionError(result.stderr)
    return set(result.stdout.split())


def commands_in_checkout(pids, marker):
    commands = []
    for pid in sorted(pids):
        process = subprocess.run(
            ["ps", "-ww", "-p", pid, "-o", "args="],
            capture_output=True, text=True, timeout=5,
        )
        if process.returncode not in (0, 1):
            raise AssertionError(process.stderr)
        command = process.stdout.strip()
        if str(ROOT) + os.sep in command or marker in command:
            commands.append(f"{pid}: {command}")
    return commands


@unittest.skipUnless(os.name == "posix" and shutil.which("pgrep"), "requires POSIX and pgrep")
class FaultInjectionTests(unittest.TestCase):
    def exercise_fault(self, script, fault, expected):
        before = matching_pids()
        with tempfile.TemporaryDirectory(prefix="taskdesk-fault-") as directory:
            env = {**clean_environment(), "TMPDIR": directory, "NB_HARNESS_FAULT": fault}
            try:
                result = subprocess.run(
                    [sys.executable, str(ROOT / "scripts" / script)],
                    cwd=ROOT, env=env, capture_output=True, text=True, timeout=120,
                )
            finally:
                deadline = time.monotonic() + 3
                while True:
                    remaining = commands_in_checkout(matching_pids() - before, Path(directory).name)
                    if not remaining or time.monotonic() >= deadline:
                        break
                    time.sleep(0.025)
                self.assertFalse(remaining, f"processes leaked after {fault}: {remaining}")
            output = result.stdout + result.stderr
            self.assertEqual(result.returncode, 1, output)
            self.assertRegex(output, expected)

    def require_binaries(self, *paths):
        missing = [str(path.relative_to(ROOT)) for path in paths if not os.access(path, os.X_OK)]
        if missing:
            self.skipTest(f"build required: {', '.join(missing)}")
        if not shutil.which("moon"):
            self.skipTest("verifier builds with MoonBit")

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS desktop host")
    def test_desktop_fault_after_proxy_spawn(self):
        self.require_binaries(SERVER, DESKTOP)
        self.exercise_fault(
            "verify_desktop_e2e.py", "fail_after_spawn:drop proxy",
            r"HarnessFaultError: injected harness fault \(fail_after_spawn\): drop proxy",
        )

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS desktop host")
    def test_desktop_marker_timeout(self):
        self.require_binaries(SERVER, DESKTOP)
        self.exercise_fault(
            "verify_desktop_e2e.py", "timeout:desktop marker",
            r"HarnessTimeoutError: desktop marker \w+ timed out",
        )

    @unittest.skipUnless(shutil.which("lsof"), "verifier requires lsof")
    def test_server_fault_after_http_spawn(self):
        self.require_binaries(SERVER)
        self.exercise_fault(
            "verify_e2e.py", "fail_after_spawn:server --http",
            r"HarnessFaultError: injected harness fault \(fail_after_spawn\): server --http",
        )


sys.path.insert(0, str(ROOT / "scripts"))
import verify_desktop_e2e as desktop_e2e  # noqa: E402
import verify_e2e as server_e2e  # noqa: E402
from proc_harness import ProcessHarness  # noqa: E402


@unittest.skipUnless(os.name == "posix", "requires POSIX")
class LineProtocolTests(unittest.TestCase):
    """Review finding B1: the desktop verifier reads only complete lines, decodes MCP replies
    strictly and takes the drop proxy's port from its first line."""

    def writer(self, harness, payload):
        return harness.spawn("writer", [sys.executable, "-c", f"import os, time; os.write(1, {payload!r})"])

    def mcp(self, harness, payload):
        agent = desktop_e2e.McpStdio.__new__(desktop_e2e.McpStdio)
        agent.managed = self.writer(harness, payload)
        agent.process = agent.managed.process
        return agent

    def test_b1_mcp_reply_needs_its_newline(self):
        with ProcessHarness("b1-mcp") as harness:
            with self.assertRaisesRegex(AssertionError, "closed before answering"):
                self.mcp(harness, b'{"id":3,"result":{}}').result(3, timeout=5)

    def test_b1_mcp_reply_is_decoded_strictly(self):
        with ProcessHarness("b1-mcp") as harness:
            with self.assertRaises(UnicodeDecodeError):
                self.mcp(harness, b'{"id":3,"result":{"x":"\xff"}}\n').result(3, timeout=5)

    def test_b1_desktop_marker_needs_its_newline(self):
        with tempfile.TemporaryDirectory() as directory, ProcessHarness("b1-marker") as harness:
            desktop = desktop_e2e.Desktop.__new__(desktop_e2e.Desktop)
            desktop.log_path = Path(directory) / "desktop.log"
            desktop.lines = []
            desktop.managed = self.writer(harness, b"[taskdesk] TASKDESK_SMOKE_PASS")
            desktop.process = desktop.managed.process
            with self.assertRaisesRegex(AssertionError, "the desktop exited"):
                desktop.expect("TASKDESK_SMOKE_PASS", timeout=5)

    def test_b1_proxy_port_comes_from_its_first_line(self):
        with tempfile.TemporaryDirectory() as directory, ProcessHarness("b1-proxy") as harness:
            fake = Path(directory) / "fake_proxy.py"
            fake.write_text(
                "import time\nprint('unexpected')\n"
                "print('drop_proxy listening on http://127.0.0.1:34015', flush=True)\ntime.sleep(30)\n"
            )
            original = desktop_e2e.PROXY
            desktop_e2e.PROXY = fake
            try:
                with self.assertRaisesRegex(RuntimeError, "did not report a port: 'unexpected'"):
                    desktop_e2e.Proxy(harness, 1, Path(directory) / "proxy.log")
            finally:
                desktop_e2e.PROXY = original

    def test_server_mcp_reply_is_read_through_the_harness(self):
        # The harness drains stdout on its own thread, so a reader of the raw pipe never sees
        # the reply.
        with ProcessHarness("server-mcp") as harness:
            managed = harness.spawn(
                "writer", [sys.executable, "-c", "import os; os.write(1, b'{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\\n')"]
            )
            self.assertEqual(server_e2e.McpStdio(managed).result(2), {})


class ConsistencyTests(unittest.TestCase):
    def test_sibling_python_harness_matches(self):
        sibling = ROOT.parent / "nativebit"
        if not sibling.is_dir():
            self.skipTest("sibling NativeBit checkout unavailable")
        relative = "scripts/proc_harness.py"
        self.assertEqual((ROOT / relative).read_bytes(), (sibling / relative).read_bytes())


FORMATTED_SOURCE = b"///|\npub fn answer() -> Int32 {\n  42\n}\n"
UNFORMATTED_SOURCE = b"///|\npub fn answer()->Int{42}\n"


@unittest.skipUnless(shutil.which("moon") and os.access("/bin/bash", os.X_OK), "requires MoonBit and /bin/bash")
class PreMergeCheckTests(unittest.TestCase):
    """scripts/pre_merge_check.sh on a one-module workspace whose moon.work also lists a sibling
    checkout, under the system /bin/bash (3.2 on macOS)."""

    def fixture(self):
        directory = tempfile.TemporaryDirectory(prefix="taskdesk-pre-merge-test-")
        self.addCleanup(directory.cleanup)
        root = Path(directory.name) / "taskdesk"
        (root / "scripts").mkdir(parents=True)
        shutil.copyfile(ROOT / "scripts/pre_merge_check.sh", root / "scripts/pre_merge_check.sh")
        (root / "moon.work").write_text('members = [\n  "./server",\n  "../sibling",\n]\n')
        (root / "server").mkdir()
        (root / "server/moon.mod").write_text('name = "test/server"\n')
        (root / "server/moon.pkg").write_text("\n")
        (root / "server/lib.mbt").write_bytes(FORMATTED_SOURCE)
        sibling = Path(directory.name) / "sibling"
        sibling.mkdir()
        (sibling / "moon.mod").write_text('name = "test/sibling"\n')
        (sibling / "moon.pkg").write_text("\n")
        (sibling / "dirty.mbt").write_bytes(UNFORMATTED_SOURCE)
        self.git(root, "init", "--quiet")
        self.git(root, "add", "--all")
        self.git(root, "-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-m", "fixture")
        return root, sibling

    def git(self, root, *args):
        subprocess.run(["git", *args], cwd=root, check=True, capture_output=True, timeout=30)

    def check(self, root, *args):
        result = subprocess.run(
            ["/bin/bash", "scripts/pre_merge_check.sh", "--module", "server", *args],
            cwd=root, env=clean_environment(), capture_output=True, text=True, timeout=120,
        )
        return result, result.stdout + result.stderr

    def test_b4_sibling_checkout_is_never_written(self):
        root, sibling = self.fixture()
        result, output = self.check(root)
        self.assertEqual((sibling / "dirty.mbt").read_bytes(), UNFORMATTED_SOURCE, output)
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("[4/4] Running change-specific tests (0 command(s))", output)
        self.assertIn("PRE_MERGE_CHECK_PASS", output)

    def assert_blocked(self, relative, unformatted):
        root, _ = self.fixture()
        path = root / relative
        path.write_bytes(unformatted)
        self.git(root, "add", relative)
        result, output = self.check(root)
        self.assertEqual(result.returncode, 1, output)
        self.assertIn("FAIL: moon fmt produced formatting changes", result.stderr)
        self.assertIn(relative, result.stderr)
        self.assertNotIn("[2/4]", output)
        self.assertNotEqual(path.read_bytes(), unformatted)

    def test_unformatted_source_is_blocked(self):
        self.assert_blocked("server/lib.mbt", UNFORMATTED_SOURCE)

    def test_b3_unformatted_moon_pkg_is_blocked(self):
        self.assert_blocked("server/moon.pkg", b'import {\n      "moonbitlang/core/math"   ,\n}\n')

    def test_b5_failing_pipeline_in_a_test_command_fails(self):
        root, _ = self.fixture()
        result, output = self.check(root, "--test", "true", "--test", "false | cat")
        self.assertNotEqual(result.returncode, 0, output)
        self.assertNotIn("PRE_MERGE_CHECK_PASS", output)

if __name__ == "__main__":
    unittest.main()
