"""Checks for pre-registration and restartability, independent of Julia timing."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import design
import run


class DesignTests(unittest.TestCase):
    def test_blocks(self):
        self.assertEqual(design.blocks([9,7,5], [30,0], [3,1]), [(9,30),(7,30),(5,30),(9,0)])
        with self.assertRaises(ValueError):
            design.blocks([9,9], [0], [2])
        self.assertEqual(len(design.BLOCKS),150)
        self.assertEqual(sum(design.validation(*k) for k in design.BLOCKS),7)
        self.assertEqual(len(set(design.SEEDS)),100)
        self.assertEqual(design.sample(), (design.HERE/"seeds.txt").read_bytes())

    def test_unexpected_keys(self):
        row = dict(seed="1", volume="0", regime="five", method="common")
        for table in ([], [row,row]):
            with self.assertRaises(ValueError):
                run.check_manifest(table,[(1,0)],"x")

    def test_design(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"design").mkdir()
            (root/"design/network_D.csv").write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError,"Unexpected D input"):
                run.context(root)


class RecoveryTests(unittest.TestCase):
    def run_batch(self, interrupt):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root/"receipts").mkdir()
        tasks = {f"runs/{k}":(k,"pin","audit") for k in ("a","b")}
        ctx = {"version":"synthetic"}

        def job(cmd,log,j):
            log.write_text("ok")
            j.update(exit_code=0, peak_rss_bytes=1, wall_s=1, max_pressure=1, swapout_bytes=0)
            for path,(name,_,_) in tasks.items():
                dest = Path(cmd[6])/path
                dest.mkdir(parents=True)
                (dest/"metrics.csv").write_text(f"run_id,clock\n{name},72000\n")
            return "complete"

        def stop(root,path,j):
            # Lose control between renames, with no tapes in either location.
            (root/"runs").mkdir()
            (path.with_suffix(".partial")/"runs/a").rename(root/"runs/a")
            raise KeyboardInterrupt

        with patch.object(run,"guard",job), patch.object(run,"context",return_value=ctx):
            if interrupt:
                with patch.object(run,"publish",stop), self.assertRaises(KeyboardInterrupt):
                    run.launch(root,ctx,{},tasks)
                with self.assertRaisesRegex(ValueError,"interrupted publication"):
                    run.validate(root,ctx)
            else:
                run.launch(root,ctx,{},tasks)
        self.assertEqual(run.validate(root,ctx,True), tasks)
        self.assertEqual(run.validate(root,ctx), tasks)
        with self.assertRaisesRegex(ValueError,"Changed source"):
            run.validate(root,dict(ctx,version="new"),True)
        hashes = run.files(root/"runs")
        (root/"runs/a/metrics.csv").write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError,"Corrupt"):
            run.validate(root,ctx,True)
        return hashes

    def test_resumed_and_uninterrupted(self):
        self.assertEqual(self.run_batch(True),self.run_batch(False))


if __name__=="__main__":
    unittest.main()
