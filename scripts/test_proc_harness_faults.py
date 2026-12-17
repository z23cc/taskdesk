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


class ConsistencyTests(unittest.TestCase):
    def test_sibling_python_harness_matches(self):
        sibling = ROOT.parent / "nativebit"
        if not sibling.is_dir():
            self.skipTest("sibling NativeBit checkout unavailable")
        relative = "scripts/proc_harness.py"
        self.assertEqual((ROOT / relative).read_bytes(), (sibling / relative).read_bytes())

    @unittest.skipUnless(shutil.which("moon") and shutil.which("bash"), "requires MoonBit and bash")
    def test_pre_merge_check_blocks_unformatted_moonbit(self):
        # The spec fixture allows this test to run without sibling MoonBit modules.
        with tempfile.TemporaryDirectory(prefix="taskdesk-pre-merge-test-") as directory:
            fixture = Path(directory)
            (fixture / "scripts").mkdir()
            (fixture / "spec").mkdir()
            script = "scripts/pre_merge_check.sh"
            shutil.copyfile(ROOT / script, fixture / script)
            (fixture / "spec/moon.mod").write_text('name = "test/format_gate"\n')
            (fixture / "spec/moon.pkg").touch()
            source = fixture / "spec/fixture.mbt"
            unformatted = b"///|\nfn format_gate_fixture()->Int{42}\n"
            source.write_bytes(unformatted)
            subprocess.run(
                ["git", "init", "--quiet"], cwd=fixture, check=True, timeout=10
            )
            subprocess.run(
                ["git", "add", "spec"], cwd=fixture, check=True, timeout=10
            )
            result = subprocess.run(
                ["bash", script, "--module", "spec"], cwd=fixture, env=clean_environment(),
                capture_output=True, text=True, timeout=60,
            )
            output = result.stdout + result.stderr
            self.assertEqual(result.returncode, 1, output)
            self.assertIn("FAIL: moon fmt produced formatting changes", output)
            self.assertIn("spec/fixture.mbt", result.stderr)
            self.assertNotIn("[2/4]", output)
            self.assertNotEqual(source.read_bytes(), unformatted)


if __name__ == "__main__":
    unittest.main()
