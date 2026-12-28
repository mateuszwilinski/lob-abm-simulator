"""Run, resume or replay the predeclared study under the IIa desktop guard."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import signal
import sys
import time

from design import ARMS, BLOCKS, BUDGET, DIGEST, HERE, PILOT, SEEDS, SPEC, validation

sys.path.insert(0, str(HERE.parent))
from opening_study.run import (ROOT, VERSION, digest, files, guard, read, require,
                               save_receipt as save)
from funding_dynamics.runner import publish
from funding_dynamics.audit import joined, key, keyed, opening

# state_hashes and export_hashes are emitted by both Julia paths.
STATE_FIELDS = frozenset(("clock last_id highest_id live book_hash owners_hash accounts_hash queued "
                          "pending_followers processed queue_hash events mid_hash event_hash tie_hash").split())
COMPARISON_FIELDS = STATE_FIELDS | {"identity", "mid_csv", "event_csv", "mid_bytes", "event_bytes"}


def source():
    # Match the IIa input identity including the Julia and TOML content pin.
    paths = [ROOT / f for f in ("Project.toml", "Manifest.toml")]
    for name in ("src", "experiments", "benchmark"):
        paths.extend(p for p in (ROOT / name).rglob("*") if p.suffix in (".jl", ".toml"))
    return joined(["julia=1.12.4", "word=64", "endian=little", "threads=1", "openblas=1"] +
                  sorted(f"{p.relative_to(ROOT)} {digest(p)}" for p in paths))


def context(root):
    require(files(root/"design") == PILOT["inputs"], "Unexpected D input")
    # Include the analysis, guard and tests. Ignore generated caches and OS files.
    paths = [ROOT/f for f in ("LICENSE", ".gitignore", "Project.toml", "Manifest.toml", "README.md")]
    for name in (".github", "benchmark", "src", "experiments", "test", "scripts", "examples"):
        paths.extend(p for p in (ROOT/name).rglob("*")
                     if p.is_file() and p.suffix != ".pyc" and p.name != ".DS_Store")
    return dict(design=DIGEST, inputs=PILOT["inputs"], julia=VERSION, content=source(),
                tree=joined(sorted(f"{p.relative_to(ROOT)} {digest(p)}" for p in paths)),
                python=sys.version.split()[0], load_path="@:@stdlib", threads=1, blas=1)


def check_manifest(rows, blocks, code):
    keys = [(s,v,g,m) for s,v in blocks for g in ARMS for m in SPEC["methods"]]
    index = keyed(rows, key, keys, "manifest")
    require(list(index) == keys, "Incorrect design order")
    identity = ("seed volume regime B order_hash accounts_hash raw_hash price_tail owner_tail "
                "config_hash fundamental_hash registry_hash agent_hash tie_hash content_hash").split()
    unique, sources, raw = {}, {}, {}
    for (s,v,g,m),r in index.items():
        opening.check(r, B=BUDGET[g], content_hash=code, graph_hash=PILOT["inputs"]["network_D.csv"],
                      first_id=v+1, highest_id=v, identity=joined([r[k] for k in identity]))
        shared = index[s,v,g,"common"]
        donor = index[s,v,"extreme","natural"]
        for k in ("raw_hash","price_tail","owner_tail","market_hash","min_B","fundamental_hash",
                  "bid_cents","ask_units","raw_prefix_0","raw_prefix_100"):
            require(r[k] == donor[k], f"Inconsistent block {s}-{v} {k}")
        tail = (r["agent_hash"],r["tie_hash"],r["scheduler_hash"])
        require(sources.setdefault(s,tail) == tail, "Different initial models")
        for size,k in ((v,"raw_hash"),(0,"raw_prefix_0"),(100,"raw_prefix_100")):
            if size <= v:
                require(raw.setdefault((s,size),r[k]) == r[k], "Opening prefix disagreement")
        require(r["config_hash"] == shared["config_hash"], "Inconsistent treatments")
        if m == "common":
            for k in ("owners_hash","registry_hash","order_hash","rank_hash","commitment_hash"):
                require(r[k] == donor[k], f"Inconsistent donor {k}")
        same = r["owners_hash"] == shared["owners_hash"]
        require(same == (shared["identity"] == r["identity"]) ==
                (int(r["changed_bids"])+int(r["changed_asks"]) == 0), "Unproven alias")
        if same:
            for k in ("order_hash","rank_hash","commitment_hash","registry_hash","accounts_hash"):
                require(r[k] == shared[k], "Aliased paths disagree")
        require(same or (v != 0 and g != "extreme"), "Required alias absent")
        reuse = m == "natural" and same
        name = f"{s}-{v}-{g}-{'common' if reuse else m}"
        opening.check(r, run_id=name, reused=int(reuse))
        require((name in unique)==reuse and unique.setdefault(name,r["identity"])==r["identity"],
                "Unexpected run key")
    require(len(set(unique.values()))==len(unique), "Duplicate start")
    return unique


def read_manifest(root, blocks, ctx):
    rows = [r for s,v in blocks for r in opening.rows(root/f"starts/{s}-{v}/starts.csv")]
    check_manifest(rows,blocks,ctx["content"])
    return rows


def match_csv(folder, expected=None):
    rows = keyed(opening.rows(folder/"comparison.csv"), lambda r:r["field"], COMPARISON_FIELDS, "comparison")
    require(all(r["ordinary"] == r["audit"] for r in rows.values()), "Different paths")
    data = {k:r["audit"] for k,r in rows.items()}
    if expected:
        require(expected==data["identity"], "Different input")
    return data


def result(folder,task):
    name,pin,kind = task
    if kind=="start":
        seed,vol = map(int,name.split("-"))
        check_manifest(list(opening.rows(folder/"starts.csv")),[(seed,vol)],source())
    else:
        metrics, = opening.rows(folder/"metrics.csv")
        opening.check(metrics, run_id=name, clock=72000)
        if kind != "audit":
            data = match_csv(folder,pin if kind=="pair" else None)
            require(all(data[k]==metrics.get(k) for k in STATE_FIELDS), "Comparison mismatch")
    return files(folder)


def validate(root,ctx,resume=False):
    """Receipt hashes are checked even on completed batches. No tapes are required."""
    done = {}
    for path in sorted((root/"receipts").glob("*.json")):
        j = json.loads(path.read_text())
        require(j["context"] == ctx, "Changed source, inputs, design or environment")
        if j["status"] == "verified" and resume:
            publish(root,path,j)
        if j["status"] != "complete":
            require(j["status"] != "verified", "Finish interrupted publication with --resume")
            continue
        require(j["exit_code"]==0 and 0<j["peak_rss_bytes"]<=1536*2**20 and 0<j["wall_s"]<=90
                and j["max_pressure"]<4 and j["swapout_bytes"]<=512*2**20
                and digest(path.with_suffix(".log"))==j["log_hash"], "Guard or log mismatch")
        require(set(j["items"]) == j["outputs"].keys() and len(j["items"])==len(j["outputs"])
                and j["command"][7:]==[",".join([i,*j["tasks"][i]]) for i in j["items"]],
                "Receipt coverage")
        for item,hashes in j["outputs"].items():
            require(item not in done and files(root/item)==hashes, f"Corrupt or duplicate {item}")
            done[item] = tuple(j["tasks"][item])
    actual = {f"{p}/{x.name}" for p in ("starts","runs","repeat","pilot") for x in (root/p).glob("*")}
    require(actual == done.keys(),"Missing or unregistered folders")
    return done


def launch(root,ctx,done,tasks):
    path = root/"receipts"/f"{time.time_ns()}.json"
    stage = path.with_suffix(".partial")
    log = path.with_suffix(".log")
    cmd = ["julia","--startup-file=no","--threads=1","--project=.",
           "benchmark/paired_funding/main.jl","$OUT","$OUT/receipts/"+stage.name]
    cmd.extend(",".join([k,*v]) for k,v in tasks.items())
    job = dict(status="started",items=list(tasks),tasks=tasks,command=cmd,
               outputs={},traces={},context=ctx)
    print(path.stem,*tasks,flush=True)
    save(path,job)
    try:
        status = guard([s.replace("$OUT",str(root)) for s in cmd],log,job)
        job["status"] = status if status!="complete" else "checking"
        job["log_hash"] = digest(log) if log.exists() else ""
        if status!="complete":
            print("Interrupted",status,path.stem,flush=True)
            return status
        require(ctx==context(root),"Inputs changed during job")
        for item,task in tasks.items():
            job["outputs"][item] = result(stage/item,task)
        job["status"] = "verified"
    except BaseException as e:
        job.update(status=type(e).__name__,reason=str(e))
        raise
    finally:
        save(path,job)
    publish(root,path,job)
    done.update(tasks)
    print(f"Completed {len(done)} items, {job['wall_s']:.2f} s, {job['peak_rss_bytes']/2**20:.1f} MiB",
          flush=True)
    return status


def chunks(tasks, limit):
    for i in range(0,len(tasks),limit):
        yield dict(list(tasks.items())[i:i+limit])


def submit(root,ctx,done,tasks,limit):
    for k,t in tasks.items():
        require(done.get(k,t)==t, f"Task metadata mismatch {k}")
    pending = {k:v for k,v in tasks.items() if k not in done}
    def execute(batch):
        status = launch(root,ctx,done,batch)
        if status=="complete":
            return
        if status=="pressure":
            time.sleep(20)
        if len(batch)>1 and status in ("rss","timeout","pressure"):
            for half in chunks(batch,(len(batch)+1)//2):
                execute(half)
        else:
            raise RuntimeError(f"Stopped {status} {list(batch)}. See receipts.")
    for batch in chunks(pending,limit):
        execute(batch)


def names(r):
    return "-".join(map(str,key(r)))


def plan(rows):
    tasks = {}
    for m in SPEC["methods"]:
        for r in rows:
            if r["method"]!=m or r["reused"]=="1":
                continue
            s,v,_,_ = key(r)
            uid = r["run_id"]
            tasks["runs/"+uid] = (uid,r["identity"],"pair" if validation(s,v) else "audit")
    return tasks


def controls(rows):
    first = SEEDS[0]
    lookup = {names(r):r for r in rows}
    keys = [f"{first}-100-extreme-natural",*(f"{first}-100-{a}-common" for a in reversed(ARMS))]
    return {"repeat/"+k:(k,lookup[k]["identity"],"pair") for k in keys}


def check_repeats(root, rows):
    lookup = {names(r):r for r in rows}
    for path,(name,pin,_) in controls(rows).items():
        folder = root/path
        original = root/"runs"/lookup[name]["run_id"]
        require(match_csv(folder,pin)==match_csv(original,pin),"Repeat export or state")
        for table in ("flow","accounts","owner","market","examples"):
            require(digest(folder/(table+".csv"))==digest(original/(table+".csv")), "Repeat "+table)
        a, = opening.rows(folder/"metrics.csv")
        b, = opening.rows(original/"metrics.csv")
        require(dict(a,run_id=b["run_id"],method=b["method"])==b,"Repeat audit")


def pilots():
    return {"pilot/"+k:(k,"-","pilot") for k in SPEC["validation"]["pilot"]}


def starts(blocks):
    return {f"starts/{s}-{v}":(f"{s}-{v}","-","start") for s,v in blocks}


def run(root,ctx,args):
    done = validate(root,ctx,args.resume)
    require(not done or args.resume, "Use --resume or a new destination")
    if args.pilot:
        submit(root,ctx,done,pilots(),2)
        return
    selected = args.select or []
    blocks = BLOCKS
    if selected or args.block:
        subset = {tuple(map(int, x.split("-")[:2])) for x in selected or [args.block]}
        require(subset <= set(BLOCKS), "Unknown block")
        blocks = [b for b in BLOCKS if b in subset]
    elif args.first:
        blocks = blocks[:1]
    # The first measured block includes every distinct start, then repeats.
    full = not (selected or args.block)
    if full:
        submit(root,ctx,done,starts(blocks[:1]),1)
        first = read_manifest(root,blocks[:1],ctx)
        submit(root,ctx,done,plan(first),7)
        submit(root,ctx,done,controls(first),4)
        check_repeats(root,first)
        print("First block verified",flush=True)
    submit(root,ctx,done,starts(blocks),24)
    rows = read_manifest(root,blocks,ctx)
    tasks = plan(rows)
    if selected:
        index = {names(r):r["run_id"] for r in rows}
        require(set(selected)<=index.keys(),"Unknown logical key")
        tasks = {f"runs/{index[k]}":tasks[f"runs/{index[k]}"] for k in selected}
    print(len(blocks),"blocks",len(tasks),"distinct cases",flush=True)
    # Keep the first block separate from later, measured batches. Never drop a
    # large arm. A guarded interruption splits the pending batch in half.
    outstanding = {k:v for k,v in tasks.items() if k not in done}
    for k,v in tasks.items():
        require(done.get(k,v)==v,"Changed manifest identity")
    batch, load = {}, 0
    for item,t in outstanding.items():
        heavy = t[0].split("-")[2] in ("generous","mild","unrestricted")
        weight = (4 if heavy else 2) * (2 if t[2]=="pair" else 1)
        if batch and (load+weight > 74 or len(batch)>=args.batch):
            submit(root,ctx,done,batch,len(batch))
            batch,load = {},0
        batch[item]=t
        load+=weight
    if batch:
        submit(root,ctx,done,batch,len(batch))
    if args.reference:
        from extract import details_hash
        ref = args.reference
        expected = {r["run_id"]:r for r in opening.rows(ref/"runs.csv")}
        original = {names(r):r for r in opening.rows(ref/"manifest.csv")}
        for r in rows:
            require(dict(r,status="complete")==original[names(r)], "Regenerated opening")
        for item,(name,_,_) in tasks.items():
            require(details_hash(root/item)==expected[name]["details_hash"], "Regenerated tables "+item)
            print("Matched",item,expected[name]["details_hash"],flush=True)
    print("Verified",len(tasks),"distinct results",flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out",type=Path)
    parser.add_argument("--resume",action="store_true")
    parser.add_argument("--batch",type=int,default=24)
    parser.add_argument("--reference",type=Path,help="Compare regenerated paths with compact evidence")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--pilot",action="store_true")
    mode.add_argument("--first",action="store_true")
    mode.add_argument("--select",nargs="+",help="Logical seed-volume-regime-method keys")
    mode.add_argument("--block",help="seed-volume")
    args = parser.parse_args()
    root = args.out.resolve()
    require(not root.is_relative_to(ROOT) and args.batch>0,"Use an external destination and positive batch")
    os.environ.update(JULIA_LOAD_PATH="@:@stdlib",JULIA_NUM_THREADS="1",OPENBLAS_NUM_THREADS="1")
    require(read("julia","--version")==VERSION,"Use Julia 1.12.4")
    signal.signal(signal.SIGTERM,lambda *_:sys.exit(143))
    (root/"receipts").mkdir(exist_ok=True)
    with (root/"receipts/.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(root,context(root),args)


if __name__=="__main__":
    main()
