"""Sequential, restartable launcher for the initialization-only opening study."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
VERSION = "julia version 1.12.4"
GRAPH = "d9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41"
LIMIT = 1536 * 2**20
TIMEOUT = 90
SAMPLE = [17, 24, 30, 65]
SEEDS = dict(design=[], pilot=SAMPLE, repeat=SAMPLE, fixtures=[17], full=list(range(1, 1001)))
LINUX = sys.platform.startswith("linux")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def source_digest():
    paths = [ROOT / "Project.toml", ROOT / "Manifest.toml"]
    for folder in ("src", "experiments", "benchmark"):
        paths.extend(p for p in (ROOT / folder).rglob("*") if p.suffix in (".jl", ".toml"))
    entries = {str(p.relative_to(ROOT)): digest(p) for p in paths}
    return hashlib.sha256(json.dumps(entries, sort_keys=True).encode()).hexdigest()


def files(folder):
    require(folder.is_dir() and not folder.is_symlink(), f"Invalid output directory {folder}")
    result = {}
    for p in sorted(folder.rglob("*")):
        require(not p.is_symlink(), f"Unexpected link {p}")
        if p.is_file():
            result[str(p.relative_to(folder))] = digest(p)
    require(result, f"Empty or missing output {folder}")
    return result


def key(mode, seeds):
    return mode if not seeds else f"{mode}/{seeds[0]:04}-{seeds[-1]:04}"


def save_receipt(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
    tmp.replace(path)


def publish(receipt, data, location, dest):
    """Keep the verified receipt intact until both publication steps succeed."""
    if location != dest:
        dest.parent.mkdir(exist_ok=True)
        location.rename(dest)
    save_receipt(receipt, dict(data, status="complete"))


def validate_design(design):
    require(design.get("network_D.csv") == GRAPH and {"template.toml", "study.toml"} <= design.keys(),
            "Invalid D inputs")


def checked(root, mode, source, design, *, resume=False):
    """Validate the entire prefix before finishing any interrupted publication."""
    seen, names, staged, pending = [], set(), set(), []
    folder = root / mode
    require(not folder.is_symlink(), f"Unexpected link {folder}")
    for path in sorted((root / "jobs").glob(mode + "-*.json")):
        r = json.loads(path.read_text())
        if r["status"] not in ("complete", "verified"):
            continue
        seeds = r["seeds"]
        require(bool(seeds) == (mode != "design"), f"Invalid seeds at {path.name}")
        name = key(mode, seeds)
        require(r["output"] == name and name not in names and r["mode"] == mode,
                f"Duplicate or incorrect output at {path.name}")
        require(r["source_sha256"] == source and r["design"] == design and r["julia"] == VERSION,
                f"Source, Julia or input mismatch at {name}")
        require(r["exit_code"] == 0 and 0 < r["peak_rss_bytes"] <= LIMIT and
                0 < r["wall_s"] <= TIMEOUT and r["max_pressure"] < 4, f"Guard failed at {name}")
        dest = location = root / name
        if r["status"] == "verified":
            require(resume, f"Interrupted publication at {name}. Run {mode} --resume")
            part = path.with_suffix(".partial")
            require(not part.is_symlink() and not dest.is_symlink() and part.exists() != dest.exists(),
                    f"Expected exactly one staged or published directory for {name}")
            if part.exists():
                location = part
                staged.add(name)
            pending.append((path, r, location, dest))
        require(files(location) == r["files"], f"Changed files at {name}")
        if mode == "design":
            validate_design(r["files"])
        names.add(name)
        seen.extend(seeds)
    actual = set()
    if folder.exists():
        actual = {mode} if mode == "design" else {str(p.relative_to(root)) for p in folder.iterdir()}
    require(names - staged == actual, f"Missing or unregistered {mode} output")
    require(seen == SEEDS[mode][:len(seen)], f"Duplicate or missing seeds in {mode}")
    for publication in pending:
        publish(*publication)
    return seen


def check_design(root, source):
    checked(root, "design", source, {})
    return files(root / "design")


def verify(root, mode):
    """Offline check of collected files and seed coverage. No Julia invocation."""
    root = Path(root)
    source = source_digest()
    design = check_design(root, source)
    if mode != "design":
        require(checked(root, mode, source, design) == SEEDS[mode], f"Incomplete {mode}")


def read(*cmd):
    return subprocess.check_output(cmd, text=True, timeout=4).strip()


def system_memory():
    if LINUX:
        pages = re.search(r"^pswpout\s+(\d+)", Path("/proc/vmstat").read_text(), re.M)[1]
        psi = Path("/proc/pressure/memory")
        if psi.exists():
            avg = float(re.search(r"full avg10=([0-9.]+)", psi.read_text())[1])
            level = 4 if avg >= 10 else 2 if avg >= 2 else 1
        else:
            available = int(re.search(r"MemAvailable:\s+(\d+)", Path("/proc/meminfo").read_text())[1])
            level = 4 if available < 256 * 1024 else 1
    else:
        pages = re.search(r"^Swapouts:\s+(\d+)", read("/usr/bin/vm_stat"), re.M)[1]
        level = int(read("/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"))
    return int(pages) * os.sysconf("SC_PAGE_SIZE"), level


def guard(cmd, log, record):
    """Monitor one process group from startup. Keep the final high-water mark."""
    first, level = system_memory()
    prev, bursts = first, 0
    record.update(max_pressure=level, rss_limit_bytes=LIMIT, timeout_s=TIMEOUT)
    if level >= 4:
        return "pressure"
    start, wall = time.monotonic(), time.time()
    with log.open("xb") as stream:
        child = subprocess.Popen(cmd, cwd=ROOT, start_new_session=True,
                                 stdout=stream, stderr=subprocess.STDOUT)
        def done(flags):
            pid, code, stats = os.wait4(child.pid, flags)
            if pid:
                child.returncode = os.waitstatus_to_exitcode(code)
                record.update(exit_code=child.returncode,
                              peak_rss_bytes=stats.ru_maxrss * (1024 if LINUX else 1),
                              cpu_s=stats.ru_utime + stats.ru_stime)
            return pid

        status = "complete"
        try:
            while not done(os.WNOHANG):
                result = subprocess.run(["ps", "-o", "rss=", "-p", str(child.pid)],
                                        capture_output=True, text=True, timeout=3)
                if not result.stdout.strip():
                    if done(os.WNOHANG):
                        break
                    raise RuntimeError("RSS sampling failed")
                now, level = system_memory()
                record["max_pressure"] = max(level, record["max_pressure"])
                bursts = bursts + 1 if now - prev > 4 * 2**20 else 0
                prev = now
                if int(result.stdout) * 1024 > LIMIT:
                    status = "rss"
                if time.monotonic() - start > TIMEOUT:
                    status = "timeout"
                if level >= 4 or bursts >= 5 or now - first > 512 * 2**20:
                    status = "pressure"
                if status != "complete":
                    break
                time.sleep(0.45)
        finally:
            if child.returncode is None:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                done(0)
            elapsed = time.monotonic() - start
            record.update(wall_s=elapsed, sleep_estimate_s=time.time() - wall - elapsed)
            final, level = system_memory()
            record["swapout_bytes"] = final - first
            record["max_pressure"] = max(level, record["max_pressure"])
    if status == "complete":
        if child.returncode:
            return "failed"
        if elapsed > TIMEOUT:
            return "timeout"
        if record["peak_rss_bytes"] > LIMIT:
            return "rss"
        if level >= 4 or final - first > 512 * 2**20:
            return "pressure"
    return status


def job(root, mode, seeds, source, design):
    name = key(mode, seeds)
    dest = root / name
    require(not dest.exists(), f"Already exists {name}")
    tag = name.replace("/", "-") + "-" + str(time.time_ns())
    part = root / "jobs" / (tag + ".partial")
    log = part.with_suffix(".log")
    receipt = part.with_suffix(".json")
    cmd = ["julia", "--startup-file=no", "--threads=1", "--project=.",
           "benchmark/opening_study/main.jl", mode]
    if mode != "design":
        cmd.append(str(root / "design"))
    cmd.append(str(part))
    if mode == "design" and (root/"frozen.csv").exists():
        require(digest(root/"frozen.csv")==GRAPH,"Unexpected frozen graph")
        cmd.append(str(root/"frozen.csv"))
    if seeds:
        cmd.append(",".join(map(str, seeds)))

    def portable(text):
        for path, label in ((root, "$OUT"), (ROOT, "$ROOT"), (Path.home(), "$HOME")):
            text = text.replace(str(path), label)
        text = text.replace(str(ROOT).replace(str(Path.home()), "~"), "$ROOT")
        return re.sub(r"(?:/private)?/var/folders/[^/]+/[^/]+/T/", "$TMPDIR/", text)

    data = dict(mode=mode, seeds=seeds, output=name, command=list(map(portable, cmd)),
                julia=VERSION, source_sha256=source, design=design, status="started")

    save_receipt(receipt, data)
    print(name, "starting", flush=True)
    try:
        status = guard(cmd, log, data)
        if status == "complete":
            data["files"] = files(part)
            if mode == "design":
                validate_design(data["files"])
            require(source_digest() == source, "Source changed while running")
            if design:
                require(files(root / "design") == design, "Design changed while running")
        data["status"] = "verified" if status == "complete" else status
    except BaseException as exc:
        data["status"] = type(exc).__name__
        raise
    finally:
        save_receipt(receipt, data)
        if log.exists():
            log.write_text(portable(log.read_text(errors="replace")))
    # A handled signal here must not overwrite the recovery receipt.
    if status == "complete":
        publish(receipt, data, part, dest)
    print(name, status, round(data.get("wall_s", 0), 2), "s",
          round(data.get("peak_rss_bytes", 0) / 2**20, 1), "MiB", flush=True)
    require(status == "complete", f"Inspect jobs/{tag}.json and the associated log")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("mode", choices=SEEDS)
    parser.add_argument("--batch-size", type=int, default=50)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--resume", action="store_true")
    group.add_argument("--check", action="store_true")
    args = parser.parse_args()
    root, mode = args.out.resolve(), args.mode
    require(args.batch_size > 0, "Batch size must be positive")
    if args.check:
        verify(root, mode)
        print(mode, "verified offline")
        return
    require(not root.is_relative_to(ROOT), "Use an output directory outside the source root")
    require(LINUX or sys.platform == "darwin", "Guard supports Linux and macOS")
    os.environ.update(JULIA_LOAD_PATH="@:@stdlib", JULIA_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1")
    julia = shutil.which("julia")
    require(julia and read(julia, "--version") == VERSION, "Put Julia 1.12.4 first on PATH")
    os.environ["PATH"] = str(Path(julia).absolute().parent) + os.pathsep + os.environ["PATH"]
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    logs = root / "jobs"
    logs.mkdir(parents=True, exist_ok=True)
    with (logs / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        source = source_digest()
        previous = list(logs.glob(mode + "-*.json"))
        require(args.resume or not previous, "Existing jobs in this mode. Resume or choose a fresh root.")
        if mode == "design":
            checked(root, mode, source, {}, resume=args.resume)
            if not (root / "design").exists():
                job(root, mode, [], source, {})
        else:
            design = check_design(root, source)
            done = checked(root, mode, source, design, resume=args.resume)
            todo = SEEDS[mode][len(done):]
            batch = args.batch_size if mode == "full" else len(SEEDS[mode])
            for i in range(0, len(todo), batch):
                job(root, mode, todo[i:i + batch], source, design)
        verify(root, mode)


if __name__ == "__main__":
    main()
