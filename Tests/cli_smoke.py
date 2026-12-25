"""Run the built CLI and its isolated synthetic monitor processes."""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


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

    def test_white_auto(self):
        self.assertIn("推定上限 276.78", self.run_cli("white-status").stdout)
        self.assertEqual(list(self.root.iterdir()), [])
        self.run_cli("white-auto", expected=2)
        self.run_cli("white-auto", "600", "--accept-risk", expected=2)
        self.assertEqual(list(self.root.iterdir()), [])
        self.run_cli("white-save", "203.1")
        out = self.run_cli("white-auto", "--accept-risk").stdout
        self.assertIn("現在の線形設定 0.733429", out)
        self.assertIn("保存値 0.05", out)
        self.assertIn("現在の線形設定 0.05", self.run_cli("white-restore").stdout)
        self.assertFalse(self.override.exists())

    def test_white_workflow(self):
        self.assertIn("現在の線形設定 0.05", self.run_cli("white-status").stdout)
        self.assertEqual(list(self.root.iterdir()), [])
        self.run_cli("white-fit", "100", expected=2)
        self.run_cli("white-set", "2", "--accept-risk", expected=1)
        self.run_cli("white-save", "nan", expected=2)
        self.run_cli("white-apply", "--accept-risk", expected=1)
        self.assertIn("現在の線形設定 0.1015", self.run_cli("white-fit", "100", "--accept-risk").stdout)
        self.run_cli("white-save", "202.8")
        self.assertIn("元の線形設定 0.05", self.run_cli("white-set", "0.11", "--accept-risk").stdout)
        self.assertIn("現在の線形設定 0.05", self.run_cli("white-restore").stdout)
        result = self.run_cli("white-apply", "--accept-risk")
        self.assertIn("現在の線形設定 0.1015", result.stdout)
        self.assertIn("保存時の実測 202.8 nits", result.stdout)
        self.assertIn("基準白の復帰記録なし", self.run_cli("white-restore").stdout)
        self.assertFalse(self.record.exists())
        self.assertFalse(self.override.exists())

    def test_white_and_peak_are_independent(self):
        proc = self.start()
        self.wait_for(lambda: self.has_phase("confirm"))
        self.confirm(proc)
        self.run_cli("white-set", "0.08", "--accept-risk")
        self.run_cli("stop")
        self.assertEqual(proc.wait(timeout=15), 0)
        self.assert_restored()
        self.assertIn("現在の線形設定 0.08", self.run_cli("white-status").stdout)
        self.assertIn("現在の線形設定 0.05", self.run_cli("white-restore").stdout)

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
        code = self.prompt_code(proc)
        self.send(proc, code)
        self.wait_for(lambda: self.has_phase("active"))

    def prompt_code(self, proc):
        until = time.monotonic() + 9
        output = b""
        while time.monotonic() < until:
            if not select.select([proc.stdout], [], [], max(0, until - time.monotonic()))[0]:
                break
            chunk = os.read(proc.stdout.fileno(), 4096)
            if not chunk:
                break
            output += chunk
            match = re.search(r"確認番号 ([0-9]{8}) を入力", output.decode(errors="replace"))
            if match:
                return match[1]
        self.fail(output.decode(errors="replace"))

    @staticmethod
    def send(proc, line):
        proc.stdin.write(line + "\n")
        proc.stdin.flush()

    def assert_restored(self):
        self.wait_for(lambda: not self.override.exists() and not self.record.exists())

    def test_help_list_status_preview_and_refusals(self):
        self.assertIn("使い方", self.run_cli("help").stdout)
        self.assertIn("デモ HDR", self.run_cli("list").stdout)
        self.assertIn("復旧記録なし", self.run_cli("status").stdout)
        self.assertIn("HDR 情報源 合成データ", self.run_cli("diagnose").stdout)
        self.assertIn("コード 115", self.run_cli("preview", "600").stdout)
        self.run_cli("apply", "400", expected=2)
        self.run_cli("apply", "--display", "wrong", "400", "--accept-risk", expected=2)
        self.assertFalse(self.record.exists())
        self.assertFalse(self.override.exists())

    def test_bmd_registration_is_explicit_and_never_runs_in_demo(self):
        self.assertIn("bmd-register", self.run_cli("help").stdout)
        self.run_cli("bmd-register", str(uuid.uuid4()), expected=2)
        self.run_cli("bmd-unregister", expected=2)
        for args in [("bmd-register",), ("bmd-register", "invalid"), ("bmd-unregister", "extra")]:
            result = subprocess.run([str(CLI), *args], capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 2)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_preview_file_without_display_or_recovery_access(self):
        def block(prefix):
            return prefix.ljust(127, b"\0") + bytes([-sum(prefix) % 256])

        base = block(bytes([0] + [255] * 6 + [0] * 119 + [1]))
        original = base + block(bytes([2, 3, 8, 0, 0xe3, 6, 7, 1]))
        expected = base + block(bytes([2, 3, 9, 0, 0xe4, 6, 7, 1, 96]))
        path = self.root / "test edid.bin"
        path.write_bytes(original)
        self.record.write_bytes(b"{")
        result = self.run_cli("preview-file", str(path), "400")
        self.assertIn("現在 未指定", result.stdout)
        self.assertIn("コード 96", result.stdout)
        self.assertIn(hashlib.sha256(original).hexdigest(), result.stdout)
        self.assertIn(hashlib.sha256(expected).hexdigest(), result.stdout)
        self.run_cli("preview-file", str(path), "nan", expected=2)
        self.run_cli("preview-file", str(path), "400", "--accept-risk", expected=2)
        self.assertEqual(path.read_bytes(), original)
        path.write_bytes(original[:-1])
        self.run_cli("preview-file", str(path), "400", expected=1)
        self.assertEqual(self.record.read_bytes(), b"{")
        self.assertEqual(set(self.root.iterdir()), {path, self.record})

    def test_read_only_commands_do_not_create_root(self):
        path = self.root / "absent"
        for args in [("list",), ("status",), ("diagnose",), ("preview", "600")]:
            with self.subTest(args=args):
                result = subprocess.run([str(CLI), "--demo", "--demo-root", str(path), *args],
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(path.exists())
        self.assertEqual(list(self.root.iterdir()), [])

    def test_diagnose_reports_corrupt_recovery_and_apply_is_refused(self):
        self.record.write_bytes(b"{")
        self.record.chmod(0o600)
        before = self.record.stat()

        for args in [("diagnose",), ("apply", "400", "--accept-risk"),
                     ("watch", "400", "--accept-risk")]:
            with self.subTest(args=args):
                result = self.run_cli(*args, expected=1)
                if args[0] == "diagnose":
                    self.assertIn("復旧記録を確認できません", result.stderr)
                    self.assertIn("HDR 情報源 合成データ", result.stdout)
                    self.assertNotIn("復旧記録なし", result.stdout)
                else:
                    self.assertEqual(result.stdout, "")
                self.assertEqual(list(self.root.iterdir()), [self.record])
                self.assertEqual(self.record.read_bytes(), b"{")
                after = self.record.stat()
                self.assertEqual(after.st_mode, before.st_mode)
                self.assertEqual(after.st_ino, before.st_ino)
                self.assertEqual(after.st_mtime_ns, before.st_mtime_ns)

    def test_read_only_commands_preserve_orphaned_recovery(self):
        proc = self.start()
        self.confirm(proc)
        clone = self.root / "orphaned"
        clone.mkdir(mode=0o700)
        for file in (self.record, self.override):
            shutil.copy2(file, clone / file.name)
        before = {file.name: file.read_bytes() for file in clone.iterdir()}
        for args, expected in [(("list",), 0), (("status",), 0), (("diagnose",), 0),
                               (("preview", "600"), 1)]:
            with self.subTest(args=args):
                result = subprocess.run([str(CLI), "--demo", "--demo-root", str(clone), *args],
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertIn("復旧記録あり", result.stdout)
                self.assertEqual({file.name: file.read_bytes() for file in clone.iterdir()}, before)
        result = subprocess.run([str(CLI), "--demo", "--demo-root", str(clone), "recover"],
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((clone / self.record.name).exists())
        self.assertFalse((clone / self.override.name).exists())

    def test_backup_creates_and_reuses_original_without_applying(self):
        first = self.run_cli("backup")
        files = list((self.root / "Backups").glob("*.bin"))
        self.assertEqual(len(files), 1)
        first_path = Path(first.stdout.strip().removeprefix("バックアップ "))
        reused_path = Path(self.run_cli("backup").stdout.strip().removeprefix("バックアップ "))
        self.assertEqual(first_path.resolve(), files[0].resolve())
        self.assertEqual(reused_path.resolve(), first_path.resolve())
        self.assertEqual(list((self.root / "Backups").glob("*.bin")), files)
        self.assertFalse(self.record.exists())
        self.assertFalse(self.override.exists())

    def test_preinput_and_wrong_generation_do_not_confirm(self):
        proc = self.start()
        self.send(proc, "yes")
        code = self.prompt_code(proc)
        self.send(proc, "yes")
        directory, = self.root.glob("Session-*")
        stale = directory / "stale"
        stale.write_text(str(uuid.uuid4()))
        stale.replace(directory / "confirm")
        self.wait_for(lambda: not (directory / "confirm").exists())
        self.assertTrue(self.has_phase("confirm"))
        self.send(proc, code)
        self.wait_for(lambda: self.has_phase("active"))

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
        self.assertIn("監視プロセスが異常終了しました。両経路で元 EDID と仮想モードの解除を確認しました。",
                      proc.stderr.read())
        self.assert_restored()


if __name__ == "__main__":
    unittest.main()
