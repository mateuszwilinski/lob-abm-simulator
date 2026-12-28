"""Exercise the actual receipt and rename protocol without launching Julia."""
import json
from pathlib import Path
import shutil
import tempfile
import unittest

import runner


class PublicationTests(unittest.TestCase):
    context = {"source": "synthetic-source"}
    moves = ("runs/a", "runs/b", "traces/a.bin", "traces/b.bin")

    def interrupted(self, moved):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        receipts = root / "receipts"
        receipts.mkdir()
        (root / "manifest").mkdir()
        (root / "manifest/manifest.csv").write_text("a\nb\n")
        manifest = runner.files(root / "manifest")

        def save(sequence, mode, status, outputs, **extra):
            receipt = receipts / f"{sequence}.json"
            log = receipt.with_suffix(".log")
            log.write_text(f"{mode} results\n")
            job = dict(mode=mode, status=status, context=self.context, outputs=outputs,
                       items=list(outputs), exit_code=0, log_hash=runner.digest(log),
                       peak_rss_bytes=1000, wall_s=1, **extra)
            runner.save(receipt, job)

        save(1, "manifest", "complete", {"manifest": manifest})
        receipt = receipts / "2.json"
        stage = receipt.with_suffix(".partial")
        (stage / "traces").mkdir(parents=True)
        outputs, traces = {}, {}
        for name in ("a", "b"):
            trace = stage / "traces" / (name + ".bin")
            trace.write_bytes(name.encode())
            traces[trace.name] = runner.digest(trace)
            folder = stage / "runs" / name
            folder.mkdir(parents=True)
            (folder / "run_meta.toml").write_text(f'trace_hash = "{traces[trace.name]}"\n')
            (folder / "flow.csv").write_text(f"{name},1\n")
            outputs["runs/" + name] = runner.files(folder)
        save(2, "batch", "verified", outputs, manifest=manifest, traces=traces)
        # Reproduce each possible interruption point before completion is saved.
        for item in self.moves[:moved]:
            (root / item).parent.mkdir(exist_ok=True)
            (stage / item).rename(root / item)
        return root, receipt, stage

    def test_recover_before_between_and_after_renames(self):
        for moved in range(len(self.moves) + 1):
            with self.subTest(moved=moved):
                root, receipt, stage = self.interrupted(moved)
                saved = json.loads(receipt.read_text())
                with self.assertRaisesRegex(ValueError, "Resume interrupted publication"):
                    runner.validate(root, self.context, resume=False, offline=True)
                self.assertEqual(json.loads(receipt.read_text()), saved)
                for resume in (True, True, False):
                    done = runner.validate(root, self.context, resume=resume)
                    self.assertEqual(done, dict(saved["outputs"], manifest=saved["manifest"]))
                    self.assertEqual(runner.files(root / "traces"), saved["traces"])
                    self.assertEqual(json.loads(receipt.read_text()), dict(saved, status="complete"))
                    self.assertFalse(any((stage / item).exists() for item in self.moves))

    def test_corrupt_or_missing_file(self):
        for path, error in (("runs/a/flow.csv", "Corrupt publication"),
                            ("traces/a.bin", "Trace mismatch")):
            for moved in (0, 4):
                with self.subTest(path=path, moved=moved):
                    root, receipt, stage = self.interrupted(moved)
                    saved = receipt.read_bytes()
                    file = (root if moved else stage) / path
                    file.write_bytes(b"changed")
                    with self.assertRaisesRegex(ValueError, error):
                        runner.validate(root, self.context, resume=True)
                    file.unlink()
                    with self.assertRaisesRegex(ValueError, "Ambiguous trace" if path.endswith(".bin") else error):
                        runner.validate(root, self.context, resume=True)
                    self.assertEqual(receipt.read_bytes(), saved)

    def test_two_copies_or_neither(self):
        for item in ("runs/b", "traces/b.bin"):
            with self.subTest(item=item):
                root, receipt, stage = self.interrupted(self.moves.index(item))
                saved = receipt.read_bytes()
                src, dst = stage / item, root / item
                (shutil.copytree if src.is_dir() else shutil.copyfile)(src, dst)
                with self.assertRaisesRegex(ValueError, "Ambiguous"):
                    runner.validate(root, self.context, resume=True)
                src.rename(root / "aside1")
                dst.rename(root / "aside2")
                with self.assertRaisesRegex(ValueError, "Ambiguous"):
                    runner.validate(root, self.context, resume=True)
                self.assertEqual(receipt.read_bytes(), saved)

    def test_changed_source_or_manifest(self):
        root, receipt, stage = self.interrupted(1)
        saved = receipt.read_bytes()
        with self.assertRaisesRegex(ValueError, "Changed source"):
            runner.validate(root, {"source": "different"}, resume=True)
        (root / "manifest/manifest.csv").write_text("b\na\n")
        with self.assertRaisesRegex(ValueError, "changed manifest"):
            runner.validate(root, self.context, resume=True)
        self.assertEqual(receipt.read_bytes(), saved)
        self.assertTrue((stage / "runs/b").is_dir())

    def test_completed_batch_from_other_manifest(self):
        root, receipt, _ = self.interrupted(4)
        job = dict(json.loads(receipt.read_text()), status="complete", manifest={})
        runner.save(receipt, job)
        with self.assertRaisesRegex(ValueError, "Manifest pin mismatch"):
            runner.validate(root, self.context, resume=True)

    def test_unverified_output_cannot_be_reused(self):
        root, receipt, _ = self.interrupted(1)
        runner.save(receipt, dict(json.loads(receipt.read_text()), status="started"))
        with self.assertRaisesRegex(ValueError, "Unregistered result"):
            runner.validate(root, self.context, resume=True)


if __name__ == "__main__":
    unittest.main()
