"""Checks for pre-registration and restartability, independent of Julia timing."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import design
import run
import verify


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


class OrdinaryEvidenceTests(unittest.TestCase):
    def setUp(self):
        seed = design.SEEDS[0]
        uid = f"{seed}-100-unrestricted-common"
        self.start = dict(seed=seed, volume=100, regime="unrestricted", method="common",
                          reused="0", run_id=uid, identity="a"*64)
        # Unrestricted runs have an accounts_hash column with an empty value.
        state = dict(clock=72000, last_id=12, highest_id=11, live=1, book_hash="b"*64,
                     owners_hash="c"*64, accounts_hash="", queued=3000, pending_followers=0,
                     processed=10, queue_hash="d"*64, events=8, mid_hash="e"*64,
                     event_hash="f"*64, tie_hash="1"*64)
        self.audit = dict(run_id=uid, **state, model_hash="2"*64)
        self.comparison = dict(identity=self.start["identity"], **state, mid_csv="3"*64,
                               event_csv="4"*64, mid_bytes=100, event_bytes=200)
        self.ordinary = dict(path="runs/"+uid, **self.comparison, model_hash=self.audit["model_hash"])

    def check_compact(self, record):
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "controls", return_value={}):
            root = Path(tmp)
            verify.write(root/"ordinary.csv", [record])
            verify.write(root/"runs.csv", [self.audit])
            verify.check_validation(root, [self.start])

    def test_complete_ordinary_schema(self):
        self.check_compact(self.ordinary)
        for field in self.audit.keys() - {"run_id"}:
            with self.subTest(changed=field), self.assertRaisesRegex(ValueError, "Validation mismatch"):
                self.check_compact(dict(self.ordinary, **{field:"0"*64}))
        for field in self.ordinary:
            with self.subTest(missing=field), self.assertRaisesRegex(ValueError, "ordinary.csv schema"):
                self.check_compact({k:v for k,v in self.ordinary.items() if k != field})
        with self.assertRaisesRegex(ValueError, "ordinary.csv schema"):
            self.check_compact(dict(self.ordinary, extra="unexpected"))

    def test_missing_audit_field(self):
        del self.audit["book_hash"]
        with self.assertRaisesRegex(ValueError, "Validation mismatch"):
            self.check_compact(self.ordinary)

    def test_comparison_schema(self):
        rows = [dict(field=k, ordinary=v, audit=v) for k,v in self.comparison.items()]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            verify.write(root/"comparison.csv", rows)
            self.assertEqual(run.match_csv(root), {k:str(v) for k,v in self.comparison.items()})
            (root/"incomplete").mkdir()
            verify.write(root/"incomplete/comparison.csv", [r for r in rows if r["field"] != "processed"])
            with self.assertRaisesRegex(ValueError, "comparison"):
                run.match_csv(root/"incomplete")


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
