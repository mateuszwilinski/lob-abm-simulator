"""Cross-check identical inputs and find the first actual path difference."""
import csv
from collections import defaultdict
from hashlib import sha256
from itertools import combinations
from pathlib import Path
import shutil
import struct
import sys
import tomllib

import analyze
from verify import FP, require, read

RECORD = struct.Struct("<11qdd32s")
FIELDS = "time owner action sequence eligible choice added depth last_id highest_id events bid ask event_hash".split()
TABLES = ("runs", "groups", "fingerprints", "validation", "opening", "start", "clocks",
          "chart", "constraints", "flips", "failure", "timing", "warm")


def rows(path):
    if path.exists():
        with path.open(newline="") as stream:
            yield from csv.DictReader(stream, strict=True)


def sha(path):
    with path.open("rb") as f:
        return __import__("hashlib").file_digest(f, "sha256").hexdigest()


def first_change(path1, path2, through):
    """Streaming comparison. Never mistake an unmatched suffix for a change."""
    h, count = sha256(), 0
    with path1.open("rb") as f, path2.open("rb") as g:
        while True:
            x, y = (file.read(4096*RECORD.size) for file in (f, g))
            if not x and not y:
                break
            if x == y:
                h.update(x)
                count += len(x)//RECORD.size
                continue
            for i in range(0, max(len(x), len(y)), RECORD.size):
                a, b = x[i:i+RECORD.size], y[i:i+RECORD.size]
                if a == b:
                    count += 1
                    h.update(a)
                    continue
                times = [struct.unpack_from("<q", r)[0] for r in (a, b) if r]
                if min(times) > through:
                    return count, h.hexdigest(), []
                require(len(times) == 2, "Unexplained dispatch gap")
                records = []
                for r in (a, b):
                    *v, digest = RECORD.unpack(r)
                    records.append(dict(zip(FIELDS, [*v, digest.hex()], strict=True)))
                return count, h.hexdigest(), records
    return count, h.hexdigest(), []


def index(root, name, keys=("run",)):
    result = {}
    for r in rows(root/(name+".csv")):
        k = tuple(r[x] for x in keys)
        k = k[0] if len(k)==1 else k
        require(k not in result, "Duplicate", name, k)
        result[k] = r
    return result


def compare_paths(root, raw=None):
    """Recheck sign disagreements, common input blocks and equal-path obligations."""
    perf = index(root,"fingerprints")
    start = index(root,"start")
    flips = index(root,"flips")
    fail = index(root,"failure")
    clocks = index(root,"clocks",("run","block"))
    grid = {r["run"]:r for r in rows(root/"runs.csv") if r["interval"] == "full"}
    require(perf.keys() == start.keys() == grid.keys(), "State coverage")
    require(fail.keys() == {r for r,v in grid.items() if v["status"]=="price-stopped"}, "Price stops")
    for r in fail:
        require(int(fail[r]["time"])==int(perf[r]["stop"])+1 and
                "must be finite and positive" in fail[r]["reason"], "Unconfirmed price stop",r)
    controls = list(read(root/"validation.csv",["run","mode",*FP,"model"]))
    required = {(r,mode) for r in perf if grid[r]["seed"]=="17" for mode in ("ordinary","capture")}
    require(len(controls)==len(required), "Incomplete validation repeats")
    for c in controls:
        r,mode = c["run"],c["mode"]
        required.remove((r,mode))
        require(all(c[k]==perf[r][k] and c[k] for k in FP) and
                c["model"]==(perf[r]["model"] if mode=="capture" else ""), "Observer mismatch",r)
    orders = defaultdict(list)
    for o in rows(root/"opening.csv"):
        orders[o["run"]].append(o)
    sets = defaultdict(list)
    for r, record in grid.items():
        design, seed = record["design"], record["seed"]
        sets[design,seed].append(r)
        cfg = tomllib.loads((root/"configs"/(r+".toml")).read_text())
        n = cfg["init_volume"]
        require(cfg["seed"]==int(seed) and start[r]["tie_seed"]==str(0x5343484544554c45 ^ int(seed)),
                "Seed",r)
        require(len(orders[r])==int(start[r]["live"])==n and
                [int(o["id"]) for o in orders[r]]==list(range(1,n+1)), "Opening coverage", r)
        require(sum(o["owner"]!=o["sampled"] for o in orders[r])==int(start[r]["reassigned"]), "Owner repairs", r)
        ends = [72000,179999,359999,539999,720000] if design=="F" else [400]
        keys = [(r,str(i+1)) for i,t in enumerate(ends) if t<=int(perf[r]["stop"])]
        require(all(int(clocks[k]["through"])==ends[int(k[1])-1] for k in keys), "Input windows",r)
        if r not in fail:
            h = sha256("".join(clocks[k]["input"] for k in keys).encode()).hexdigest()
            require(perf[r]["input"]==h, "Input digest", r)
        if raw:
            trace = raw/r/"trace.bin"
            require(trace.stat().st_size==int(perf[r]["processed"])*RECORD.size and
                    sha(trace)==perf[r]["trace"], "Trace mismatch",r)
    old = index(root,"pairs",("existing","experimental")) if not raw else {}
    inputs, pairs, changes = [], [], []
    for names in sets.values():
        for x,y in combinations(sorted(names),2):
            l,r = start[x],start[y]
            po = grid[x]["policy"]==grid[y]["policy"]
            if not po and grid[x]["rule"]!=grid[y]["rule"]:
                continue
            require(all(l[k]==r[k] for k in ("traders","fundamental","tie","tie_seed","ranks")), "Setup divergence", x,y)
            for i,j in zip(orders[x],orders[y],strict=True):
                require(all(i[k]==j[k] for k in ("id","sampled","raw","price","quantity","buy")), "Different seeds",x,y)
            different = sum(a["owner"]!=b["owner"] for a,b in zip(orders[x],orders[y],strict=True))
            same = all(l[k]==r[k] for k in ("book_hash","owner_hash"))
            require(same == (different==0) and (not po or same and l["account_hash"]==r["account_hash"]),
                    "Opening disagreement",x,y)
            common = min(int(perf[z]["stop"]) for z in (x,y))
            checked = [k for k in clocks if k[0]==x and int(clocks[k]["through"])<=common]
            require(all(clocks[x,b]["input"]==clocks[y,b]["input"] for _,b in checked),
                    "Clock or innovation mismatch", x,y)
            if perf[x]["stop"]==perf[y]["stop"]:
                require(perf[x]["input"]==perf[y]["input"], "Different inputs",x,y)
            inputs.append(dict(a=x,b=y,comparison="rule" if po else "funding",matched_opening=int(same),
                               owner_changes=different,blocks=len(checked),through=max(
                                   [int(clocks[k]["through"]) for k in checked],default=0)))
            if not po:
                continue
            require(x.endswith("existing") and y.endswith("experimental"),"Rule labels")
            f,g = [flips[z] if z in flips and int(flips[z]["time"])<=common else {} for z in (x,y)]
            require(bool(f)==bool(g), "Unpaired first disagreement",x,y)
            ordinal = int(f["ordinal"]) if f else 0
            if f:
                require(all(f[k]==g[k] for k in "ordinal time owner order bid ask lag fundamental z w forecast q".split())
                        and f["buy"]=="0" and g["buy"]=="1" and float(f["forecast"])>float(f["fundamental"])
                        and "NaN" in (f["bid"],f["ask"]), "Initial flip state",x,y)
            if raw:
                n,h,records = first_change(raw/x/"trace.bin",raw/y/"trace.bin",common)
                for z,info in zip((x,y),records):
                    changes.append(dict(run=z,ordinal=n+1,**info))
                change = n+1 if records else 0
            else:
                p = old[x,y]
                n,h,change = int(p["equal_prefix"]),p["prefix_sha256"],int(p["change"])
            if not ordinal:
                require(not change and perf[x]["stop"]==perf[y]["stop"] and
                        all(perf[x][k]==perf[y][k] for k in perf[x] if k!="run"), "Unexplained divergence",x,y)
            if change:
                require(0<ordinal<=change==n+1, "Divergence before a direction change",x,y)
            elif perf[x]["stop"]==perf[y]["stop"]:
                require(n==int(perf[x]["processed"])==int(perf[y]["processed"]) and
                        h==perf[x]["trace"]==perf[y]["trace"], "Incomplete equality",x,y)
            pairs.append(dict(existing=x,experimental=y,through=common,first_flip=ordinal,
                              flip_time=f.get("time",""),change=change,equal_prefix=n,prefix_sha256=h))
    if raw:
        for name,data in (("inputs",inputs),("pairs",pairs),("differences",changes)):
            analyze.write(root,name,data)
    else:
        for name,data in (("inputs",inputs),("pairs",pairs)):
            require(list(rows(root/(name+".csv")))==[{k:str(v) for k,v in r.items()} for r in data],
                    "Pair evidence",name)
        changed = index(root,"differences")
        require(set(changed)=={p[k] for p in pairs if p["change"] for k in ("existing","experimental")},
                "Missing first difference")
        for p in pairs:
            if p["change"]:
                c,d = [changed[p[k]] for k in ("existing","experimental")]
                require(int(c["ordinal"])==int(d["ordinal"])==p["change"] and
                        any(c[k]!=d[k] for k in FIELDS), "Inconsistent change",p)


def collect(out):
    raw = out/"paths"
    root = out/"evidence"
    root.mkdir()
    (root/"configs").mkdir()
    paths = sorted(raw.iterdir())
    for path in paths:
        shutil.copyfile(path/"config.toml",root/"configs"/(path.name+".toml"))
    for name in TABLES:
        data = [r for p in paths for r in rows(p/(name+".csv"))]
        if data:
            analyze.write(root,name,data)
    compare_paths(root, raw)
    if (out/"scope").read_text().strip()=="full":
        analyze.build(root,out/"summary")
    print(f"Checked {len(paths)} trajectories",flush=True)


if __name__=="__main__":
    compare_paths(Path(sys.argv[1]))
