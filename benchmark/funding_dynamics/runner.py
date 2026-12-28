"""One guarded Julia process at a time. A job can publish several independent pairs."""
import argparse
import csv
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import sys
import time
import tomllib

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from opening_study.run import ROOT, VERSION, digest, files, guard, read, require, source_digest

REPEATS = ["17-0-extreme-common", "17-1000-five-natural", "17-1000-five-common",
           "17-100-generous-natural", "17-100-unrestricted-natural"]
ARMS = ("unrestricted", "generous", "five", "extreme")
SPEC = tomllib.loads((HERE / "pilot.toml").read_text())


def context(root):
    require(files(root/"design") == SPEC["inputs"], "Incorrect D design or graph")
    return dict(design=SPEC["inputs"], source=source_digest(), julia=VERSION,
                guard=digest(HERE.parent/"opening_study/run.py"), runner=digest(Path(__file__)))


def save(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, sort_keys=True, indent=2)+"\n")
    tmp.replace(path)


def publish(root, receipt, job):
    # A verified receipt is the authority for each staged or already moved item.
    # This includes the case where the last rename beat the completion receipt.
    temp = receipt.with_suffix(".partial")
    for item, hashes in job["outputs"].items():
        src, dst = temp/item, root/item
        require(src.exists() != dst.exists(), f"Ambiguous publication {item}")
        require(files(src if src.exists() else dst) == hashes, f"Corrupt publication {item}")
        if src.exists():
            dst.parent.mkdir(parents=True, exist_ok=True)
            src.rename(dst)
    for name, sha in job["traces"].items():
        src, dst = temp/"traces"/name, root/"traces"/name
        require(src.exists() != dst.exists(), f"Ambiguous trace {name}")
        require(digest(src if src.exists() else dst) == sha, f"Trace mismatch {name}")
        if src.exists():
            dst.parent.mkdir(exist_ok=True)
            src.rename(dst)
    job["status"] = "complete"
    save(receipt, job)


def validate(root, ctx, resume, offline=False):
    done = {}
    manifest = {}
    for path in sorted((root/"receipts").glob("*.json")):
        job = json.loads(path.read_text())
        require(job["context"] == ctx, "Changed source, guard, interpreter or inputs")
        if job["status"] == "verified" and resume:
            publish(root, path, job)
        if job["status"] != "complete":
            require(job["status"] != "verified", "Resume interrupted publication first")
            continue
        require(job["exit_code"] == 0 and job["peak_rss_bytes"] <= 1536*2**20
                and job["wall_s"] <= 90 and digest(path.with_suffix(".log")) == job["log_hash"],
                "Resource or log discrepancy")
        require(sorted(job["items"]) == sorted(job["outputs"]), "Unexpected receipt coverage")
        if job["mode"] == "batch":
            require(manifest and job["manifest"] == manifest, "Manifest pin mismatch")
        for item, hashes in job["outputs"].items():
            require(item not in done and files(root/item) == hashes, f"Duplicate or changed {item}")
            done[item] = hashes
            if item == "manifest":
                manifest = hashes
            if item.startswith("runs/"):
                name = Path(item).name+".bin"
                h = tomllib.loads((root/item/"run_meta.toml").read_text())["trace_hash"]
                require(job["traces"][name] == h, "Trace pin")
                if not offline:
                    require(digest(root/"traces"/name) == h, "Missing or altered source tape")
    for name in ("fixtures","manifest","runs/*","repeat/*","perf/*/*"):
        for path in root.glob(name):
            require(str(path.relative_to(root)) in done, f"Unregistered result {path.name}")
    return done


def expected(root):
    with (root/"manifest/manifest.csv").open() as f:
        rows = list(csv.DictReader(f))
    require(len(rows) == 56, "Manifest size")
    paths, jobs = {}, {}
    for row in rows:
        key = "-".join(row[k] for k in ("seed","volume","regime","method"))
        require(key not in paths, "Duplicate logical key")
        paths[key] = (row["run_id"], row["identity"])
        if row["reused"] == "0":
            require(key == row["run_id"], "Wrong primary key")
            jobs["runs/"+key] = (key,row["identity"],"ordinary")
    require(len(jobs)==40, "Pilot size")
    for key, (primary, value) in paths.items():
        require(jobs["runs/"+primary][1] == value, "Unproven alias")
    for key in REPEATS:
        jobs["repeat/"+key] = (key,paths[key][1],"audit")
    for arm in ARMS:
        key = f"17-100-{arm}-common"
        for i,r in enumerate(("warm","1","2","3")):
            jobs[f"perf/{key}/{r}"] = (key,paths[key][1],"ordinary" if i%2 else "audit")
    return jobs, paths


def check_run(folder, identity):
    data = files(folder)
    meta = tomllib.loads((folder/"run_meta.toml").read_text())
    require(meta["identity"]==identity and meta["clock"]==72000, "Run input or clock mismatch")
    with (folder/"comparison.csv").open() as f:
        pairs = list(csv.DictReader(f))
    require(pairs and all(r["ordinary"] == r["audit"] for r in pairs), "Different paths")
    return data, meta


def launch(root, ctx, done, mode, items, jobs=None, paths=None):
    stamp = str(time.time_ns())
    path = root/"receipts"/(stamp+".json")
    stage = path.with_suffix(".partial")
    log = path.with_suffix(".log")
    cmd = ["julia","--startup-file=no","--threads=1","--project=.",
           "benchmark/funding_dynamics/main.jl", mode, "$OUT", "$OUT/receipts/"+stage.name]
    job = dict(status="started", context=ctx, command=cmd, items=items, mode=mode,
               outputs={}, traces={}, comparisons={})
    if mode == "batch":
        job["manifest"] = done["manifest"]
        cmd.extend(",".join((item,*jobs[item])) for item in items)
    print("Starting",stamp,*items,flush=True)
    save(path,job)
    try:
        status = guard([s.replace("$OUT",str(root)) for s in cmd],log,job)
        job["status"] = status if status != "complete" else "checking"
        require(status == "complete", f"Stopped {stamp} ({status})")
        job["log_hash"] = digest(log)
        require(context(root)==ctx, "Inputs changed during job")
        if mode == "batch":
            require(files(root/"manifest")==done["manifest"], "Changed manifest")
        for item in items:
            folder = stage/item
            if mode == "batch":
                key, identity, order = jobs[item]
                data, meta = check_run(folder,identity)
                if item.startswith("runs/"):
                    name = key+".bin"
                    require(digest(stage/"traces"/name)==meta["trace_hash"], "Tape digest")
                    job["traces"][name] = meta["trace_hash"]
                else:
                    origin = "runs/"+paths[key][0]
                    checks = {k:v for k,v in data.items() if k!="timing.csv"}
                    require(checks=={k:v for k,v in done[origin].items() if k!="timing.csv"},
                            f"Replay mismatch at {item}")
                    job["comparisons"][item] = dict(origin=origin, hashes=checks)
                    for name in checks:
                        if name != "run_meta.toml":
                            (folder/name).unlink()
            job["outputs"][item] = files(folder)
        job["status"] = "verified"
    finally:
        save(path,job)
    publish(root,path,job)
    done.update(job["outputs"])
    print("Complete",round(job["wall_s"],2),"s",round(job["peak_rss_bytes"]/2**20),"MiB",flush=True)


def complete(root,ctx,one=None):
    done = validate(root,ctx,False,offline=True)
    jobs, paths = expected(root)
    required = {"manifest","fixtures"} | ({"runs/"+one} if one else set(jobs))
    require(set(done)==required, "Missing or unexpected runs")
    receipts = [json.loads(p.read_text()) for p in (root/"receipts").glob("*.json")]
    for item in required - {"manifest","fixtures"}:
        key, identity, order = jobs[item]
        require(tomllib.loads((root/item/"run_meta.toml").read_text())["identity"]==identity,
                f"Bad run identity {item}")
        receipt = next(r for r in receipts if r["status"]=="complete" and item in r["items"])
        require(",".join((item,key,identity,order)) in receipt["command"], "Wrong run argument")
        if not item.startswith("runs/"):
            origin = "runs/"+paths[key][0]
            hashes = {k:v for k,v in done[origin].items() if k!="timing.csv"}
            require(receipt["comparisons"][item]==dict(origin=origin,hashes=hashes)
                    and done[item]["run_meta.toml"]==hashes["run_meta.toml"], "Replay evidence")
    print("Verified",len(required),"registered results")


def run(args,root):
    ctx = context(root)
    if args.check:
        complete(root,ctx,args.one)
        return
    require(not root.is_relative_to(ROOT), "Use a fresh destination outside the checkout")
    require(args.batch_size>0, "Invalid batch size")
    os.environ.update(JULIA_LOAD_PATH="@:@stdlib", JULIA_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1")
    require(shutil.which("julia") and read("julia","--version")==VERSION,"Use Julia 1.12.4")
    signal.signal(signal.SIGTERM,lambda *_:sys.exit(143))
    logs = root/"receipts"
    logs.mkdir(exist_ok=True)
    with (logs/".lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(args.resume or not list(logs.glob("*.json")), "Use --resume or fresh output")
        done = validate(root,ctx,args.resume)
        for key in ("fixtures","manifest"):
            if key not in done:
                launch(root,ctx,done,key,[key])
            if args.stop_after==key:
                return
        jobs,paths = expected(root)
        groups = []
        if args.one:
            require("runs/"+args.one in jobs,"Choose a primary run ID")
            groups.append(["runs/"+args.one])
        else:
            for prefix in ("runs/","repeat/"):
                todo = [s for s in jobs if s.startswith(prefix) and s not in done]
                groups.extend(todo[i:i+args.batch_size] for i in range(0,len(todo),args.batch_size))
            for arm in ARMS:
                groups.append([s for s in jobs if s.startswith(f"perf/17-100-{arm}-")])
        for batch in groups:
            pending = [s for s in batch if s not in done]
            if pending:
                launch(root,ctx,done,"batch",pending,jobs,paths)
        complete(root,ctx,args.one)


if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("out",type=Path)
    p.add_argument("--resume",action="store_true")
    p.add_argument("--check",action="store_true")
    p.add_argument("--batch-size",type=int,default=5)
    p.add_argument("--one",metavar="RUN_ID")
    p.add_argument("--stop-after",choices=("fixtures","manifest"))
    args=p.parse_args()
    run(args,args.out.resolve())
