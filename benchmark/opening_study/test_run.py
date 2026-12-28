"""Exercise the launcher with a tiny stand-in for the guarded Julia process."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import sys
import tempfile
import unittest
from unittest.mock import patch

import run


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.calls = []
        self.enterContext(patch.dict(os.environ))
        self.enterContext(patch.dict(run.SEEDS, full=[1, 2]))
        self.enterContext(patch.object(run, "GRAPH", hashlib.sha256(b"D").hexdigest()))
        self.enterContext(patch.object(run, "guard", self.generate))
        self.enterContext(patch.object(run.shutil, "which", return_value="/usr/bin/julia"))
        self.enterContext(patch.object(run, "read", return_value=run.VERSION))
        self.addCleanup(signal.signal, signal.SIGTERM, signal.getsignal(signal.SIGTERM))
        old = signal.signal(signal.SIGINT, signal.default_int_handler)
        self.addCleanup(signal.signal, signal.SIGINT, old)

    def generate(self, cmd, log, record):
        self.calls.append(record["seeds"])
        part = log.with_suffix(".partial")
        part.mkdir()
        if record["mode"] == "design":
            (part / "network_D.csv").write_bytes(b"D")
            (part / "template.toml").touch()
            (part / "study.toml").touch()
        else:
            (part / "cases.csv").write_text(cmd[-1])
        record.update(exit_code=0, peak_rss_bytes=1024, wall_s=0.1, max_pressure=1)
        return "complete"

    def launch(self, mode, *args):
        with patch.object(sys, "argv", ["run.py", str(self.root), mode, *args]):
            run.main()

    def interrupt(self, after, sig, mode="full"):
        if mode == "full":
            self.launch("design")
        rename = Path.rename

        def interrupted(part, dest):
            if after:
                rename(part, dest)
            signal.raise_signal(sig)

        error = KeyboardInterrupt if sig == signal.SIGINT else SystemExit
        with patch.object(Path, "rename", interrupted), self.assertRaises(error):
            self.launch(mode, "--batch-size", "1")
        receipt, = (self.root / "jobs").glob(mode + "-*.json")
        return receipt

    def test_before_rename(self):
        self.check_resume(False, signal.SIGINT)

    def test_after_rename(self):
        self.check_resume(True, signal.SIGTERM)

    def check_resume(self, after, sig):
        receipt = self.interrupt(after, sig)
        saved = receipt.read_bytes()
        dest = self.root / "full/0001-0001"
        self.assertEqual(json.loads(saved)["status"], "verified")
        with self.assertRaises(ValueError):
            self.launch("full", "--check")
        self.assertEqual(receipt.read_bytes(), saved)
        self.assertEqual(dest.exists(), after)
        self.launch("full", "--resume")
        self.launch("full", "--resume")
        self.launch("full", "--check")
        self.assertEqual(self.calls, [[], [1], [2]])
        self.assertEqual(run.files(dest), json.loads(saved)["files"])
        self.assertEqual(json.loads(receipt.read_text())["status"], "complete")

    def test_design_resume(self):
        self.interrupt(True, signal.SIGINT, "design")
        self.launch("design", "--resume")
        self.launch("design", "--check")
        self.assertEqual(self.calls, [[]])

    def test_interrupted_again_during_recovery(self):
        receipt = self.interrupt(False, signal.SIGTERM)
        saved = receipt.read_bytes()
        with patch.object(run, "save_receipt", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.launch("full", "--resume")
        self.assertTrue((self.root / "full/0001-0001").is_dir())
        self.assertEqual(receipt.read_bytes(), saved)
        self.launch("full", "--resume")
        self.assertEqual(self.calls, [[], [1], [2]])

    def test_output_alone_is_insufficient(self):
        receipt = self.interrupt(True, signal.SIGINT)
        saved = json.loads(receipt.read_text())
        for change in (dict(status="KeyboardInterrupt"), dict(source_sha256="changed"),
                       dict(design={}), dict(exit_code=1), dict(seeds=[1, 2, 1])):
            with self.subTest(change=change):
                edited = dict(saved, **change)
                receipt.write_text(json.dumps(edited))
                with self.assertRaises(ValueError):
                    self.launch("full", "--resume")
                self.assertEqual(json.loads(receipt.read_text()), edited)
                self.assertEqual(self.calls, [[], [1]])

    def test_tampered_staging(self):
        self.check_tampering(False)

    def test_tampered_destination(self):
        self.check_tampering(True)

    def check_tampering(self, after):
        receipt = self.interrupt(after, signal.SIGTERM)
        saved = receipt.read_bytes()
        dest = self.root / "full/0001-0001"
        folder = dest if after else receipt.with_suffix(".partial")
        (folder / "cases.csv").write_text("changed")
        with self.assertRaisesRegex(ValueError, "Changed files"):
            self.launch("full", "--resume")
        self.assertEqual(receipt.read_bytes(), saved)
        self.assertEqual(dest.exists(), after)
        self.assertEqual(self.calls, [[], [1]])

    def test_ambiguous_or_missing_output(self):
        receipt = self.interrupt(False, signal.SIGINT)
        part = receipt.with_suffix(".partial")
        dest = self.root / "full/0001-0001"
        shutil.copytree(part, dest)
        with self.assertRaises(ValueError):
            self.launch("full", "--resume")
        dest.rename(self.root / "aside")
        part.rename(self.root / "other")
        with self.assertRaises(ValueError):
            self.launch("full", "--resume")
        self.assertEqual(self.calls, [[], [1]])


if __name__ == "__main__":
    unittest.main()
