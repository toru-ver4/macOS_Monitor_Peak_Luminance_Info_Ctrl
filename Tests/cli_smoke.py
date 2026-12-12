"""Run the built CLI and its isolated synthetic monitor processes."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest


CLI = Path(sys.argv.pop(1)).resolve()


class CLISmoke(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="monitor-peak-smoke-")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.cmd = [str(CLI), "--demo", "--demo-root", str(self.root)]
        self.record = self.root / "Recovery.json"
        self.override = self.root / "SyntheticOverride.bin"

    def run_cli(self, *args, expected=0):
        done = subprocess.run([*self.cmd, *args], capture_output=True, text=True, timeout=20)
        self.assertEqual(done.returncode, expected, done.stdout + done.stderr)
        return done

    def start(self, command="apply"):
        proc = subprocess.Popen([*self.cmd, command, "400", "--accept-risk"],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.cleanup_process, proc)
        return proc

    def cleanup_process(self, proc):
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
        try:
            proc.communicate(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.communicate()
        if self.record.exists():
            result = subprocess.run([*self.cmd, "recover"], capture_output=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr.decode())

    def wait_for(self, condition, seconds=9):
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            if condition():
                return
            time.sleep(0.05)
        self.fail("monitor did not reach expected state")

    def has_phase(self, phase):
        return any(result["state"]["phase"] == phase for result in self.statuses())

    def statuses(self):
        for file in self.root.glob("Session-*/status.json"):
            try:
                yield json.loads(file.read_text())
            except FileNotFoundError:
                continue

    def confirm(self, proc):
        self.wait_for(lambda: self.has_phase("confirm"))
        proc.stdin.write("yes\n")
        proc.stdin.flush()
        self.wait_for(lambda: self.has_phase("active"))

    def assert_restored(self):
        self.wait_for(lambda: not self.override.exists() and not self.record.exists())

    def test_help_list_status_preview_and_refusals(self):
        self.assertIn("使い方", self.run_cli("help").stdout)
        self.assertIn("デモ HDR", self.run_cli("list").stdout)
        self.assertIn("復旧記録なし", self.run_cli("status").stdout)
        self.assertIn("コード 115", self.run_cli("preview", "600").stdout)
        self.run_cli("apply", "400", expected=2)
        self.run_cli("apply", "--display", "wrong", "400", "--accept-risk", expected=2)
        self.assertFalse(self.record.exists())
        self.assertFalse(self.override.exists())

    def test_confirm_and_sigint(self):
        proc = self.start()
        self.confirm(proc)
        proc.send_signal(signal.SIGINT)
        self.assertEqual(proc.wait(timeout=15), 130)
        self.assert_restored()

    def test_external_stop_while_confirmed(self):
        proc = self.start("watch")
        self.confirm(proc)
        self.run_cli("stop")
        self.assertEqual(proc.wait(timeout=15), 0)
        self.assert_restored()

    def test_confirmation_timeout(self):
        proc = self.start()
        self.wait_for(lambda: self.has_phase("confirm"))
        self.assertEqual(proc.wait(timeout=19), 1)
        self.assert_restored()

    def test_monitor_survives_parent_death(self):
        proc = self.start()
        self.confirm(proc)
        proc.kill()
        proc.wait(timeout=5)
        self.assert_restored()

    def test_parent_recovers_after_monitor_death(self):
        proc = self.start()
        self.confirm(proc)
        worker_pid, = (result["workerPID"] for result in self.statuses())
        self.assertGreater(worker_pid, 1)
        self.assertNotEqual(worker_pid, proc.pid)
        os.kill(worker_pid, signal.SIGKILL)
        self.assertEqual(proc.wait(timeout=12), 1)
        self.assert_restored()


if __name__ == "__main__":
    unittest.main()
