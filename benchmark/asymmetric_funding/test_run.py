"""Small Python workers exercise actual signals, process cleanup and restart."""
from pathlib import Path
import signal
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import run
else:
    import run


SHORT = run.TASKS[3:7]
LONG = next(i for i in run.TASKS if i.endswith("-long"))
WORKER = """
from pathlib import Path
import os, signal, sys, time
root, stage, *items = sys.argv[1:]
flag = Path(root)/'interrupt'
for item in items:
    dest = Path(stage)/item
    dest.mkdir(parents=True)
    (dest/'data').write_text(item)
    print(item, flush=True)
    if flag.exists():
        mode = flag.read_text()
        if mode == 'error':
            sys.exit(7)
        if mode != 'timeout':
            os.kill(os.getppid(), getattr(signal, mode))
        time.sleep(20)
"""


def check(folder, item):
    run.require((folder/"data").read_text() == item, "Different task")


def worker(cmd, log, job, lock):
    """Fast successful stand-in when the test concerns publication, not process control."""
    log.write_text("worker")
    stage = log.with_suffix(".partial")
    for item in job["items"]:
        (stage/item).mkdir(parents=True)
        (stage/item/"data").write_text(item)
    job.update(exit_code=0, peak_rss_bytes=10, sample_rss_bytes=1, cpu_s=1, wall_s=2,
               started_ns=1, sleep_estimate_s=0,
               max_pressure=1, swapout_bytes=0, swapout_bursts=0)
    return "complete"


class JobTests(unittest.TestCase):
    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.root = self.base/"test"
        self.root.mkdir()
        self.command = [sys.executable, "-c", WORKER]
        self.enterContext(patch.object(run, "JULIA", self.command))
        self.enterContext(patch.object(run, "system_memory", return_value=(0, 1)))
        self.enterContext(patch.object(run, "check", side_effect=check))
        self.ctx = {"synthetic": True}
        self.enterContext(patch.object(run, "context", return_value=self.ctx))
        self.receipt = self.root/"receipts/000001.json"

    def execute(self, items=SHORT, resume=False, root=None):
        root = root or self.root
        with run.writer(root) as lock:
            run.submit(root, items, 8, resume, lock)

    def verify_identity(self, items, *, actual=False):
        reference = self.base/"reference"
        reference.mkdir()
        with patch.object(run, "guard", run.guard if actual else worker):
            self.execute(items, root=reference)
        self.assertEqual(run.audit(self.root, items), run.audit(reference, items))
        run.compare(self.root, reference, items)

    def interrupted(self, signame, status, exc):
        flag = self.root/"interrupt"
        flag.write_text(signame)
        with self.assertRaises(exc):
            self.execute(SHORT[:2])
        record = run.load(self.receipt)
        self.assertEqual(record["status"], status)
        self.assertEqual(record["exit_code"], -signal.SIGKILL)
        self.assertTrue(record["partial"])
        self.assertFalse(list((self.root/"runs").iterdir()))
        with self.assertRaisesRegex(ValueError, "Missing verified"):
            run.audit(self.root, SHORT[:2])
        flag.unlink()
        self.execute(SHORT[:2], resume=True)
        jobs = [run.load(p) for p in sorted(self.receipt.parent.glob("*.json"))]
        self.assertEqual([len(j["items"]) for j in jobs], [2, 1, 1])
        self.assertEqual(run.load(self.receipt), record)
        self.verify_identity(SHORT[:2], actual=True)
        staged = self.receipt.with_suffix(".partial")/SHORT[0]/"data"
        staged.write_text("changed")
        with self.assertRaisesRegex(ValueError, "interrupted job"):
            run.audit(self.root, SHORT[:2])

    def test_manual_interrupt(self):
        self.interrupted("SIGINT", "KeyboardInterrupt", KeyboardInterrupt)

    def test_termination(self):
        self.interrupted("SIGTERM", "SystemExit", SystemExit)

    def test_actual_bounded_timeout_and_retry(self):
        # Compress the clock, never the study deadlines. The first Python worker
        # sleeps. Its retry starts from slot one in a fresh staging directory.
        flag = self.root/"interrupt"
        flag.write_text("timeout")
        monitor = run.guard

        def once(*args):
            result = monitor(*args)
            if result == "timeout":
                flag.unlink()
            return result

        with patch.multiple(run, TIMEOUT=1, EXTENDED=5, guard=once):
            self.execute([LONG])
            first = run.load(self.receipt)
            second = run.load(self.receipt.parent/"000002.json")
            self.assertEqual((first["status"], first["exit_code"]), ("timeout", -signal.SIGKILL))
            self.assertEqual((second["status"], second["timeout_s"]), ("complete", 5))
            self.verify_identity([LONG], actual=True)

    def test_abrupt_loss(self):
        with run.writer(self.root):
            job = run.History().header(self.receipt, SHORT, self.ctx)
            run.save(self.receipt, dict(job, status="started"))
            self.receipt.with_suffix(".log").write_text("unfinished")
        with self.assertRaisesRegex(ValueError, "Unfinished"):
            run.audit(self.root, SHORT)
        with patch.object(run, "guard", worker):
            self.execute(resume=True)
        jobs = [run.load(p) for p in sorted(self.receipt.parent.glob("*.json"))]
        self.assertEqual(jobs[0]["status"], "abandoned")
        self.assertEqual([len(j["items"]) for j in jobs], [4, 2, 2])
        self.verify_identity(SHORT)
        self.receipt.with_suffix(".log").write_text("edited")
        with self.assertRaisesRegex(ValueError, "Changed log"):
            run.audit(self.root, SHORT)

    def interrupt_first_save(self, number, items):
        target = self.receipt.parent/f"{number:06}.json"
        temporary = target.with_suffix(".tmp")

        def stop(path, destination):
            self.assertEqual((path, destination), (temporary, target))
            self.assertEqual(run.load(path)["status"], "started")
            raise KeyboardInterrupt

        with patch.object(Path, "replace", stop), patch.object(run, "guard") as guard:
            with self.assertRaises(KeyboardInterrupt):
                self.execute(items, resume=number > 1)
            guard.assert_not_called()
        self.assertFalse(target.exists())
        self.assertTrue(temporary.is_file())
        return temporary

    def test_uncommitted_first_receipt(self):
        temporary = self.interrupt_first_save(1, SHORT)
        original = temporary.read_bytes()
        with self.assertRaisesRegex(ValueError, "Unregistered job files"):
            run.audit(self.root, SHORT)
        with self.assertRaises(ValueError):
            self.execute()
        with self.assertRaises(ValueError):
            run.inspect(self.root, self.ctx, resume=True)
        with run.writer(self.base) as other, self.assertRaises(ValueError):
            run.inspect(self.root, self.ctx, resume=True, lock=other)
        self.assertEqual(temporary.read_bytes(), original)
        with patch.object(run, "guard", side_effect=worker) as guard:
            self.execute(resume=True)
            self.execute(resume=True)
            guard.assert_called_once()
        self.assertFalse(temporary.exists())
        self.assertEqual([p.read_bytes() for p in self.root.glob("quarantine-*/*.tmp")], [original])
        self.assertEqual(run.load(self.receipt)["status"], "complete")
        self.assertFalse((self.receipt.parent/"000002.json").exists())
        self.verify_identity(SHORT)

    def test_uncommitted_later_receipt(self):
        with patch.object(run, "guard", worker):
            self.execute(SHORT[:2])
        first_hash = run.digest(self.receipt)
        temporary = self.interrupt_first_save(2, SHORT)
        fragment = temporary.read_bytes()[:12]
        temporary.write_bytes(fragment)
        # A second interruption at the same job number must preserve both files.
        self.interrupt_first_save(2, SHORT).write_bytes(b"")
        with patch.object(run, "guard", side_effect=worker) as guard:
            self.execute(resume=True)
            guard.assert_called_once()
        self.assertCountEqual([p.read_bytes() for p in self.root.glob("quarantine-*/000002.tmp")],
                              [fragment, b""])
        self.assertEqual(run.digest(self.receipt), first_hash)
        second = run.load(temporary.with_suffix(".json"))
        self.assertEqual((second["previous"], second["items"]), (first_hash, SHORT[2:]))
        self.verify_identity(SHORT)

    def reject_uncommitted(self, root):
        with patch.object(run, "guard") as guard, patch.object(run, "publish") as publish:
            with self.assertRaises(ValueError):
                self.execute(resume=True, root=root)
            guard.assert_not_called()
            publish.assert_not_called()
        self.assertFalse(list(root.glob("quarantine-*")))

    def test_uncommitted_reject_unexpected_files(self):
        for case in ("number", "padding", "directory", "symlink", "dangling", "hardlink",
                     "log", "stage", "extra", "second", "output"):
            with self.subTest(case=case):
                root = self.base/case
                root.mkdir()
                temporary = root/"receipts/000001.tmp"
                with run.writer(root):
                    if case == "directory":
                        temporary.mkdir()
                    elif case in ("symlink", "dangling", "hardlink"):
                        target = root/"target"
                        if case != "dangling":
                            target.write_text("test")
                        if case == "hardlink":
                            temporary.hardlink_to(target)
                        else:
                            temporary.symlink_to(target)
                    else:
                        if case == "number":
                            temporary = temporary.with_name("000002.tmp")
                        elif case == "padding":
                            temporary = temporary.with_name("1.tmp")
                        elif case == "log":
                            temporary.with_suffix(".log").touch()
                        elif case == "stage":
                            temporary.with_suffix(".partial").mkdir()
                        elif case == "extra":
                            temporary.with_name("extra").touch()
                        elif case == "second":
                            temporary.with_name("000002.tmp").touch()
                        elif case == "output":
                            (root/"runs"/SHORT[0]).mkdir()
                        temporary.touch()
                info = temporary.lstat()
                self.reject_uncommitted(root)
                self.assertEqual(temporary.lstat(), info)

    def test_uncommitted_reject_conflicting_history(self):
        for case in ("started", "verified", "committed", "stale", "tampered"):
            with self.subTest(case=case), patch.object(run, "guard", worker):
                root = self.base/case
                root.mkdir()
                first = root/"receipts/000001.json"
                if case == "started":
                    with run.writer(root):
                        header = run.History().header(first, SHORT[:1], self.ctx)
                        run.save(first, dict(header, status="started"))
                elif case == "verified":
                    with patch.object(run, "publish", side_effect=KeyboardInterrupt), \
                            self.assertRaises(KeyboardInterrupt):
                        self.execute(SHORT[:1], root=root)
                else:
                    self.execute(SHORT[:1], root=root)
                if case == "tampered":
                    (root/"runs"/SHORT[0]/"data").write_text("changed")
                elif case == "stale":
                    run.save(first, dict(run.load(first), context={"synthetic": False}))
                temporary = first.with_name("000001.tmp" if case == "committed" else "000002.tmp")
                temporary.write_bytes(b"partial")
                before = first.read_bytes()
                self.reject_uncommitted(root)
                self.assertEqual(first.read_bytes(), before)
                self.assertEqual(temporary.read_bytes(), b"partial")

    def interrupt_update(self, status):
        replace = Path.replace

        def stop(path, destination):
            if destination == self.receipt and run.load(path)["status"] == status:
                raise KeyboardInterrupt
            return replace(path, destination)

        with patch.object(Path, "replace", stop), patch.object(run, "guard", worker):
            with self.assertRaises(KeyboardInterrupt):
                self.execute()
        with self.assertRaises(ValueError):
            run.audit(self.root, SHORT)
        return self.receipt.with_suffix(".tmp")

    def test_interrupted_update_from_started(self):
        temporary = self.interrupt_update("verified")
        self.assertEqual(run.load(self.receipt)["status"], "started")
        original = temporary.read_bytes()
        # A complete-looking temporary receipt cannot establish worker success.
        with patch.object(run, "guard", side_effect=worker) as guard:
            self.execute(resume=True)
            self.assertEqual(guard.call_count, 2)
        self.assertEqual(run.load(self.receipt)["status"], "abandoned")
        self.assertEqual([p.read_bytes() for p in self.root.glob("interrupted-update-*/*.tmp")],
                         [original])
        self.verify_identity(SHORT)

    def test_interrupted_update_from_verified(self):
        temporary = self.interrupt_update("complete")
        self.assertEqual(run.load(self.receipt)["status"], "verified")
        temporary.write_bytes(b"partial")
        data = self.root/"runs"/SHORT[0]/"data"
        data.write_text("changed")
        with self.assertRaisesRegex(ValueError, "Corrupt output"):
            self.execute(resume=True)
        self.assertEqual(temporary.read_bytes(), b"partial")
        data.write_text(SHORT[0])
        with patch.object(run, "guard") as guard:
            self.execute(resume=True)
            guard.assert_not_called()
        self.assertEqual(run.load(self.receipt)["recovered_after"], len(SHORT))
        self.assertEqual([p.read_bytes() for p in self.root.glob("interrupted-update-*/*.tmp")],
                         [b"partial"])
        self.verify_identity(SHORT)

    def test_between_verified_renames(self):
        rename = Path.rename

        def stop(path, target):
            rename(path, target)
            if target == self.root/"runs"/SHORT[0]:
                raise KeyboardInterrupt

        with patch.object(Path, "rename", stop), patch.object(run, "guard", worker):
            with self.assertRaises(KeyboardInterrupt):
                self.execute()
        self.assertEqual(run.load(self.receipt)["status"], "verified")
        with self.assertRaisesRegex(ValueError, "Interrupted publication"):
            run.audit(self.root, SHORT)
        # Revalidate every directory before renaming any further one.
        data = self.receipt.with_suffix(".partial")/SHORT[-1]/"data"
        data.write_text("tampered")
        with self.assertRaisesRegex(ValueError, "Corrupt output"):
            self.execute(resume=True)
        self.assertFalse((self.root/"runs"/SHORT[1]).exists())
        data.write_text(SHORT[-1])
        self.execute(resume=True)
        self.assertEqual(run.load(self.receipt)["recovered_after"], 1)
        self.verify_identity(SHORT)

    def test_unknown_exit_fails_closed(self):
        (self.root/"interrupt").write_text("error")
        with self.assertRaisesRegex(RuntimeError, "exit 7"):
            self.execute()
        self.assertEqual(run.load(self.receipt)["status"], "error")
        with self.assertRaisesRegex(ValueError, "Unresolved worker"):
            self.execute(resume=True)
        self.assertFalse(list((self.root/"runs").iterdir()))

    def test_reject_stale_input_output_receipt_and_timing_policy(self):
        with patch.object(run, "guard", worker):
            self.execute()
        with patch.object(run, "context", return_value={"synthetic": False}):
            with self.assertRaisesRegex(ValueError, "Source"):
                self.execute(resume=True)
        good = run.load(self.receipt)
        for change in (dict(status="unrecognized"), dict(timeout_s=360), dict(peak_rss_bytes=run.LIMIT+1),
                       dict(max_pressure=4), dict(swapout_bytes=run.SWAP_LIMIT+1), dict(swapout_bursts=5),
                       dict(command=["julia"]), dict(items=SHORT[::-1]), dict(wall_s=91)):
            run.save(self.receipt, dict(good, **change))
            with self.subTest(change=change), self.assertRaises(ValueError):
                run.audit(self.root, SHORT)
        run.save(self.receipt, good)
        self.receipt.write_text(self.receipt.read_text().replace('"cpu_s": 1', '"cpu_s": 2'))
        with self.assertRaisesRegex(ValueError, "Changed receipt"):
            run.audit(self.root, SHORT)
        run.save(self.receipt, good)
        self.verify_identity(SHORT)
        dest = self.root/"runs"/SHORT[0]
        (dest/"timing.csv").write_text("changed")
        run.compare(self.root, self.base/"reference", SHORT)
        with self.assertRaisesRegex(ValueError, "Corrupt output"):
            self.execute(resume=True)
        (dest/"data").write_text("changed")
        with self.assertRaisesRegex(ValueError, "Different detail"):
            run.compare(self.root, self.base/"reference", SHORT)

    def test_resource_limit_does_not_skip_unaffected_jobs(self):
        def over_limit(cmd, log, job, lock):
            worker(cmd, log, job, lock)
            if SHORT[0] in job["items"]:
                job.update(peak_rss_bytes=run.LIMIT+1, wall_s=91)
                return "rss"
            return "complete"

        with patch.object(run, "guard", over_limit):
            with self.assertRaisesRegex(ValueError, "Resource blocked"):
                self.execute()
            with self.assertRaisesRegex(ValueError, "Resource blocked"):
                self.execute(resume=True)
        self.assertEqual(set(run.audit(self.root, SHORT[1:])), set(SHORT[1:]))
        jobs = [run.load(p) for p in sorted(self.receipt.parent.glob("*.json"))]
        retries = [j for j in jobs if j["items"] == SHORT[:1]]
        self.assertEqual([j["timeout_s"] for j in retries], [90, 90])
        with self.assertRaisesRegex(ValueError, "Missing verified"):
            run.audit(self.root, SHORT)

    def test_pressure_preflight_and_cooldown(self):
        preflight = run.guard

        def pressure(cmd, log, job, lock):
            if len(job["items"]) > 1:
                return preflight(cmd, log, job, lock)
            return worker(cmd, log, job, lock)

        with patch.object(run.time, "sleep") as pause, patch.object(run, "guard", pressure), \
                patch.object(run, "system_memory", return_value=(0, 4)):
            self.execute(SHORT[:2])
            pause.assert_called_once_with(20)
        first = run.load(self.receipt)
        self.assertEqual(first["status"], "pressure")
        self.assertIsNone(first["log_hash"])
        self.assertEqual(set(run.audit(self.root, SHORT[:2])), set(SHORT[:2]))

    def test_validation_failure_never_publishes(self):
        with patch.object(run, "guard", worker), \
                patch.object(run, "check", side_effect=ValueError("validation failed")):
            with self.assertRaisesRegex(ValueError, "validation failed"):
                self.execute()
        self.assertFalse(list((self.root/"runs").iterdir()))
        with self.assertRaisesRegex(ValueError, "Unresolved worker"):
            self.execute(resume=True)

    def test_singleton_long_extension_only_after_safe_timeout(self):
        for status, deadline in (("timeout", 360), ("rss", 90), ("pressure", 90)):
            history = run.History()
            history.single[LONG] = [status]
            self.assertEqual(history.timeout(LONG), deadline)
            history.single[SHORT[0]] = [status]
            self.assertEqual(history.timeout(SHORT[0]), 90)
            history.single[LONG].append(status)
            self.assertIsNone(history.timeout(LONG))

    def test_lock_and_task_selection(self):
        with run.writer(self.root), self.assertRaises(BlockingIOError):
            self.execute()
        for items in ([], SHORT*2, ["../other"]):
            with self.assertRaises(ValueError):
                self.execute(items)


class Inputs(unittest.TestCase):
    def test_all_three_required(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"design").mkdir()
            (root/"design/network_D.csv").write_text("altered")
            with self.assertRaisesRegex(ValueError, "Unexpected D input"):
                run.context(root)


if __name__ == "__main__":
    unittest.main()
