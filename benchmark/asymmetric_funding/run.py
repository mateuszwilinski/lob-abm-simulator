"""Sequential, bounded IIc launcher and read-only job audit. See RUN.md."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time

if __package__:
    from .design import DIGEST, INPUTS, TASKS
else:
    from design import DIGEST, INPUTS, TASKS

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from opening_study.run import (ROOT, VERSION, LINUX, LIMIT, TIMEOUT, digest, files,
                               read, require, save_receipt, system_memory)

EXTENDED = 360
SWAP_LIMIT = 512 * 2**20
RESOURCE = {"rss", "timeout", "pressure"}
INTERRUPTED = {"KeyboardInterrupt", "SystemExit", "abandoned"}
JULIA = ["julia", "--startup-file=no", "--threads=1", "--project=.",
         "benchmark/asymmetric_funding/main.jl"]


def context(root):
    require(files(root/"design") == INPUTS, "Unexpected D input")
    paths = [ROOT/f for f in (".gitignore", "LICENSE", "README.md", "Project.toml", "Manifest.toml")]
    for name in (".github", "benchmark", "src", "experiments", "test", "scripts", "examples"):
        paths.extend(p for p in (ROOT/name).rglob("*")
                     if p.is_file() and p.suffix != ".pyc" and p.name != ".DS_Store")
    tree = "".join(f"{p.relative_to(ROOT)} {digest(p)}\n" for p in sorted(paths))
    return dict(design=DIGEST, inputs=INPUTS, source=hashlib.sha256(tree.encode()).hexdigest(),
                python=sys.version.split()[0], julia=VERSION, word=64, endian="little",
                load_path="@:@stdlib", threads=1, blas=1)


def check(folder, item):
    if __package__:
        from .validate import check as verify
    else:
        from validate import check as verify
    verify(folder, item)


@contextmanager
def writer(root):
    folder = root/"receipts"
    require(not folder.is_symlink() and not (root/"runs").is_symlink(), "Unexpected link")
    folder.mkdir(exist_ok=True)
    (root/"runs").mkdir(exist_ok=True)
    with (folder/".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield lock.fileno()


def exceeded(job):
    # Pre-launch pressure has no process or exit measurements.
    if (job["max_pressure"] >= 4 or job["swapout_bytes"] > SWAP_LIMIT or
            job["swapout_bursts"] >= 5):
        return "pressure"
    if max(job["peak_rss_bytes"], job["sample_rss_bytes"]) > LIMIT:
        return "rss"
    if job["wall_s"] > job["timeout_s"]:
        return "timeout"
    return None


def guard(command, log, job, lock):
    """IIb sampling plus recorded burst and RSS maxima and an explicit per-job clock."""
    first, level = system_memory()
    job.update(max_pressure=level, swapout_bytes=0, swapout_bursts=0, sample_rss_bytes=0)
    if level >= 4:
        return "pressure"
    previous, bursts = first, 0

    def sample():
        nonlocal previous, bursts
        now, level = system_memory()
        bursts = bursts + 1 if now - previous > 4 * 2**20 else 0
        previous = now
        job.update(max_pressure=max(level, job["max_pressure"]),
                   swapout_bytes=max(now-first, job["swapout_bytes"]),
                   swapout_bursts=max(bursts, job["swapout_bursts"]))

    def reap(flags):
        pid, code, stats = os.wait4(child.pid, flags)
        if pid:
            child.returncode = os.waitstatus_to_exitcode(code)
            job.update(exit_code=child.returncode,
                       peak_rss_bytes=stats.ru_maxrss * (1024 if LINUX else 1),
                       cpu_s=stats.ru_utime + stats.ru_stime)
        return pid

    # Defer asynchronous exceptions across Popen and wait4. A surviving worker
    # retains the writer lock if its launcher is killed without warning.
    interrupted = []
    handlers = {s: signal.signal(s, lambda sig, _: interrupted.append(sig))
                for s in (signal.SIGINT, signal.SIGTERM)}
    try:
        start, wall = time.monotonic(), time.time()
        job.update(started_ns=time.time_ns(), peak_rss_bytes=0)
        with log.open("xb") as stream:
            child = subprocess.Popen(command, cwd=ROOT, start_new_session=True, pass_fds=(lock,),
                                     stdout=stream, stderr=subprocess.STDOUT)
            forced = False
            try:
                while not interrupted and not reap(os.WNOHANG):
                    result = subprocess.run(["ps", "-o", "rss=", "-p", str(child.pid)],
                                            capture_output=True, text=True, timeout=3)
                    if not result.stdout.strip():
                        if reap(os.WNOHANG):
                            break
                        raise RuntimeError("RSS sampling failed")
                    job["sample_rss_bytes"] = max(job["sample_rss_bytes"], int(result.stdout)*1024)
                    sample()
                    job.update(wall_s=time.monotonic()-start)
                    if exceeded(job):
                        forced = True
                        break
                    time.sleep(0.45)
            finally:
                if child.returncode is None:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    reap(0)
                elapsed = time.monotonic() - start
                job.update(wall_s=elapsed, sleep_estimate_s=time.time()-wall-elapsed)
                sample()
    finally:
        for sig, old in handlers.items():
            signal.signal(sig, old)
    if interrupted:
        if interrupted[0] == signal.SIGTERM:
            raise SystemExit(143)
        raise KeyboardInterrupt
    if child.returncode and not (forced and child.returncode == -signal.SIGKILL):
        raise RuntimeError(f"Worker failed with exit {child.returncode}, see {log}")
    return exceeded(job) or "complete"


def save(path, record):
    body = json.dumps(record, sort_keys=True, allow_nan=False).encode()
    save_receipt(path, dict(record, sha256=hashlib.sha256(body).hexdigest()))


def load(path):
    record = json.loads(path.read_text())
    claimed = record.pop("sha256")
    body = json.dumps(record, sort_keys=True, allow_nan=False).encode()
    require(claimed == hashlib.sha256(body).hexdigest(), f"Changed receipt {path}")
    return record


def command(path, items):
    return [*JULIA, "$OUT", "$OUT/receipts/"+path.with_suffix(".partial").name, *items]


def log_hash(path):
    log = path.with_suffix(".log")
    require(not log.is_symlink(), f"Linked log {log}")
    return digest(log) if log.exists() else None


def leftovers(path):
    stage = path.with_suffix(".partial")
    require(not stage.is_symlink(), f"Linked staging area {stage}")
    if not stage.exists():
        return {}
    require(stage.is_dir(), "Bad staging area")
    partial = {}
    for p in stage.rglob("*"):
        require(not p.is_symlink(), f"Linked partial output {p}")
        if p.is_file():
            partial[str(p.relative_to(stage))] = digest(p)
    return partial


def checked_selection(items):
    require(items and len(items) == len(set(items)) and set(items) <= set(TASKS),
            "Duplicate or unknown physical task")


class History:
    """Replay the same retry limits for new submissions, restarts and final audit."""
    def __init__(self):
        self.done = {}
        self.split = {}
        self.parent = {}
        self.single = {}
        self.previous = None
        self.count = 0

    def timeout(self, item):
        attempts = self.single.get(item, [])
        if len(attempts) >= 2:
            return None
        if attempts == ["timeout"] and int(item.split("-")[3]) > 72000:
            return EXTENDED
        return TIMEOUT

    def header(self, path, items, ctx):
        checked_selection(items)
        require(not self.done.keys() & set(items), "Duplicate task")
        deadline = self.timeout(items[0])
        require(deadline and all(self.timeout(i) == deadline and
                                 self.parent.get(i) == self.parent.get(items[0]) and
                                 len(items) <= self.split.get(i, len(items)) for i in items),
                "Retry count, split or deadline")
        return dict(previous=self.previous, context=ctx, items=items, command=command(path, items),
                    timeout_s=deadline, rss_limit_bytes=LIMIT)

    def advance(self, path, job):
        items = job["items"]
        if job["status"] in {"complete", "verified"}:
            self.done.update(job["outputs"])
        else:
            for item in items:
                self.parent[item] = self.count
                self.split[item] = (len(items)+1)//2
            if len(items) == 1 and job["status"] in RESOURCE:
                self.single.setdefault(items[0], []).append(job["status"])
        self.count += 1
        self.previous = digest(path)


def publish(root, path, job, recovering=False):
    stage = path.with_suffix(".partial")
    renamed = 0
    for item in job["items"]:
        target = root/"runs"/item
        if target.exists():
            require(recovering, "Output exists")
            renamed += 1
        else:
            (stage/item).rename(target)
    job.update(status="complete", recovered_after=renamed if recovering else None)
    save(path, job)


def launch(root, ctx, history, items, lock):
    path = root/"receipts"/f"{history.count+1:06}.json"
    stage = path.with_suffix(".partial")
    job = history.header(path, items, ctx)
    require(not path.exists() and not stage.exists(), "Duplicate job")
    save(path, dict(job, status="started"))
    print(path.stem, f"{job['timeout_s']}s", *items, flush=True)
    try:
        cmd = [s.replace("$OUT", str(root)) for s in job["command"]]
        status = guard(cmd, path.with_suffix(".log"), job, lock)
        job.update(status=status, log_hash=log_hash(path))
        if status == "complete":
            require(not stage.is_symlink() and {p.name for p in stage.iterdir()} == set(items),
                    "Staging coverage")
            start = time.monotonic()
            outputs = {}
            for item in items:
                check(stage/item, item)
                outputs[item] = files(stage/item)
            job.update(status="verified", outputs=outputs, verification_s=time.monotonic()-start)
        else:
            require(status in RESOURCE and exceeded(job) == status, "Unexpected worker result")
            job["partial"] = leftovers(path)
        check_guard(job)
        require(ctx == context(root), "Study inputs changed during job")
    except BaseException as exc:
        interrupted = isinstance(exc, KeyboardInterrupt) or (
            isinstance(exc, SystemExit) and exc.code == 143)
        job.update(status=type(exc).__name__ if interrupted else "error",
                   reason=repr(exc), log_hash=log_hash(path), partial=leftovers(path))
        job.pop("outputs", None)
        save(path, job)
        raise
    # Preserve the verified receipt across the entire sequence of renames.
    save(path, job)
    if status == "complete":
        publish(root, path, job)
    history.advance(path, job)
    print(status, len(history.done), "verified,", round(job.get("wall_s", 0), 2), "s,",
          round(job.get("peak_rss_bytes", 0)/2**20, 1), "MiB", flush=True)
    return status


def check_guard(job):
    status = job["status"]
    if status == "abandoned":
        require(not {"wall_s", "exit_code", "peak_rss_bytes"} & job.keys(), "Bad abandoned job")
        return
    if status in {"KeyboardInterrupt", "SystemExit"}:
        require(job["reason"] == ("SystemExit(143)" if status == "SystemExit"
                                  else "KeyboardInterrupt()"), "Unexpected interrupt")
    if "exit_code" not in job:
        require(status in INTERRUPTED or (status == "pressure" and job["max_pressure"] >= 4
                                          and job["log_hash"] is None), "Missing guard evidence")
        return
    require(job["log_hash"] and type(job["exit_code"]) is int and job["started_ns"] > 0
            and math.isfinite(job["sleep_estimate_s"]) and
            all(math.isfinite(job[k]) and job[k] >= 0 for k in (
                "peak_rss_bytes", "sample_rss_bytes", "cpu_s", "wall_s", "max_pressure",
                "swapout_bytes", "swapout_bursts")) and job["wall_s"] > 0, "Invalid guard data")
    if status in INTERRUPTED:
        require(job["exit_code"] in (0, -signal.SIGKILL), "Unexpected exit during interruption")
        return
    if status in RESOURCE:
        require(status == exceeded(job) and job["exit_code"] in (0, -signal.SIGKILL),
                "Incorrect resource interruption")
    else:
        require(not exceeded(job) and job["exit_code"] == 0 and job["peak_rss_bytes"] > 0
                and math.isfinite(job["verification_s"]) and job["verification_s"] >= 0,
                "Guard violation")


def inspect(root, ctx, *, resume=False, recheck=False, lock=None):
    history = History()
    folder = root/"receipts"
    require(not folder.is_symlink() and not (root/"runs").is_symlink(), "Unexpected link")
    paths = sorted(folder.glob("*.json"))
    registered = {p.stem for p in paths}
    extra = [p for p in folder.iterdir() if p.name != ".lock" and
             (p.suffix not in {".json", ".log", ".partial"} or p.stem not in registered)]
    if extra:
        orphan = extra == [folder/f"{len(paths)+1:06}.tmp"]
        update = bool(paths) and extra == [paths[-1].with_suffix(".tmp")]
        require(resume and lock is not None and (orphan or update), "Unregistered job files")
        require(os.path.samestat((folder/".lock").lstat(), os.fstat(lock)), "Wrong writer lock")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    pending = None
    staged = set()
    for number, path in enumerate(paths, 1):
        require(path.name == f"{number:06}.json" and not path.is_symlink(), "Job sequence")
        job = load(path)
        items = job["items"]
        header = history.header(path, items, ctx)
        require(header == {k:job[k] for k in header}, f"Source, inputs or command changed at {path}")
        status = job["status"]
        if status == "started":
            # Never promote a worker without exit or guard evidence.
            require(resume and path == paths[-1] and job == dict(header, status="started"),
                    "Unfinished job, use --resume")
            status = "abandoned"
            job.update(status=status, log_hash=log_hash(path), partial=leftovers(path))
            pending = path, job
        require(status in RESOURCE | INTERRUPTED | {"verified", "complete"},
                f"Unresolved worker error in {path}")
        require(log_hash(path) == job["log_hash"], f"Changed log {path}")
        check_guard(job)
        if status in RESOURCE | INTERRUPTED:
            require("outputs" not in job and job["partial"] == leftovers(path),
                    f"Changed interrupted job {path}")
        else:
            stage = path.with_suffix(".partial")
            require(not stage.is_symlink() and set(items) == job["outputs"].keys(), "Bad outputs")
            if status == "verified":
                require(resume and path == paths[-1], "Interrupted publication, use --resume")
            else:
                n = job["recovered_after"]
                require(n is None or 0 <= n <= len(items), "Bad publication evidence")
            for item in items:
                target = root/"runs"/item
                if status == "verified" and not target.exists():
                    require(not target.is_symlink(), "Linked destination")
                    staged.add(item)
                    target = stage/item
                require(files(target) == job["outputs"][item], f"Corrupt output {item}")
                if recheck or status == "verified":
                    check(target, item)
            require({p.name for p in stage.iterdir()} == staged, "Unregistered staged output")
            if status == "verified":
                pending = path, job
        history.advance(path, job)
    expected = history.done.keys() - staged
    require({p.name for p in (root/"runs").iterdir()} == expected,
            "Missing or unregistered output")
    if extra:
        # A next-number orphan is possible only before launching a new job.
        # Same-number scratch belongs only to a final started/verified receipt.
        # Preserve both kinds without interpreting their contents.
        if orphan:
            require(pending is None, "Orphan conflicts with pending job")
            prefix = "quarantine-"
        else:
            require(pending is not None, "Unexpected temporary receipt update")
            prefix = "interrupted-update-"
        temporary, = extra
        info = temporary.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "Unsafe temporary receipt")
        quarantine = Path(tempfile.mkdtemp(dir=root, prefix=prefix))
        temporary.rename(quarantine/temporary.name)
        print("Quarantined", f"{quarantine.name}/{temporary.name}", flush=True)
    if pending:
        path, job = pending
        if job["status"] == "abandoned":
            save(path, job)
        else:
            publish(root, path, job, recovering=True)
        history.previous = digest(path)
    return history


def audit(root, selected=TASKS, *, recheck=True):
    history = inspect(root, context(root), recheck=recheck)
    missing = set(selected) - history.done.keys()
    require(not missing, f"Missing verified jobs ({len(missing)}) {sorted(missing)[:10]}")
    return history.done


def weight(item):
    """Cold-start headroom from the rank-one pilots. Never changes the job deadline."""
    seed, cash, stock, horizon, mode = item.split("-")
    if mode == "long":
        base = {("5000","5000"):34, ("100","100"):9, ("5","5"):3}.get((cash,stock),18)
        return base * (1.7 if seed=="20813" else 1)
    if mode == "check":
        return 16 if horizon == "144000" else 24
    return 4.5 if seed in ("20813","7557","41805") else 2.3


def submit(root, selected, batch, resume, lock):
    checked_selection(selected)
    require(batch > 0, "Invalid batch")
    ctx = context(root)
    history = inspect(root, ctx, resume=resume, lock=lock)
    require(resume or history.count == 0, "Existing jobs, use --resume")
    todo = [i for i in selected if i not in history.done]
    blocked = []
    while todo:
        first = todo[0]
        if not history.timeout(first):
            blocked.append(todo.pop(0))
            print("Resource blocked", first, history.single[first], flush=True)
            continue
        take = min(len(todo), batch, history.split.get(first, batch))
        cost = weight(first)
        for index in range(1, take):
            cost += weight(todo[index])
            if cost > 51 or history.parent.get(todo[index]) != history.parent.get(first):
                take = index
                break
        status = launch(root, ctx, history, todo[:take], lock)
        if status == "complete":
            del todo[:take]
        elif status == "pressure":
            time.sleep(20)
    require(not blocked, f"Resource blocked after bounded retries {blocked}")


def compare(root, reference, selected):
    def science(path):
        return {k:v for k,v in files(path).items() if k != "timing.csv"}
    for item in selected:
        actual = science(root/"runs"/item)
        require(actual and actual == science(reference/"runs"/item), f"Different detail {item}")
        print("Matched", item)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--resume", action="store_true")
    mode.add_argument("--audit", action="store_true")
    parser.add_argument("--select", nargs="+", default=TASKS)
    parser.add_argument("--batch", type=int, default=8)
    parser.add_argument("--compare", type=Path, help="Prior evidence root with runs/")
    args = parser.parse_args()
    root = args.root.resolve()
    require(not root.is_relative_to(ROOT) and args.batch > 0, "Use an external root and positive batch")
    checked_selection(args.select)
    if args.audit:
        audit(root, args.select)
    else:
        require(LINUX or sys.platform == "darwin", "Guard supports Linux and macOS")
        os.environ.update(JULIA_LOAD_PATH="@:@stdlib", JULIA_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1")
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
        with writer(root) as lock:
            require(read("julia", "--version") == VERSION, "Use Julia 1.12.4")
            submit(root, args.select, args.batch, args.resume, lock)
    if args.compare:
        compare(root, args.compare.resolve(), args.select)
    print("Verified", len(args.select), "requested tasks", flush=True)


if __name__ == "__main__":
    main()
