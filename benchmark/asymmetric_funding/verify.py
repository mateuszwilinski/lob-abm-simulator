"""Rebuild IIc from job receipts or verify a compact directory without Julia."""
from collections import Counter, defaultdict
from contextlib import ExitStack
from hashlib import sha256
from pathlib import Path
import argparse
import csv
import json
import shutil
import tempfile

import analyze
import opening
import resources
import run
import validate as v
from design import ARMS, DIGEST, HERE, INPUTS, LONG, PERIOD, SEEDS, STEPS, TASKS, VALIDATION, extended, task_id
from funding_dynamics.audit import keyed, require
from opening_study.audit import rows
from opening_study.run import digest, files

KEY = ["seed","BC","BS","through"]
MEASURES = [*v.TOTALS,*v.BIND,*resources.FIELDS]
DATA = [*KEY,"status","reason","stop_slot",*MEASURES]
PHYSICAL = {
    "paths":["task",*opening.START,"status","stop_slot","closed","detail_hash"],
    "details":["task","file","sha256"],
    "orders":["seed",*opening.ORDER],
    "prefixes":["task",*v.PREFIX,"owner_source_hash"],
    "ordinary":["task","clock",*v.STATE,*v.EXPORT],
    "stops":["task",*v.STOP],
    "timing":["task","mode","phase","seconds","bytes","allocations","gc_s","compile_s"],
    "jobs":["job","status","tasks","timeout_s","wall_s","cpu_s","sleep_estimate_s",
            "peak_rss_bytes","max_pressure","swapout_bytes","exit_code","verification_s",
            "receipt_hash","log_hash"],
    "windows":DATA, "endpoints":DATA,
    "cells":[*KEY,*v.DIMS,*v.CELL],
    "degree":[*KEY,"bucket",*v.BY_DEGREE]
}
SYMMETRIC = {
    5000:(98,"9a124c3da247d9ffa79d0f1816e8378ddd3f727e1ee0a376aab7a820ec2eef98"),
    100:(100,"fda8538cf65264bcccd7829299befd676a9b58609f2bb749ab7f1004931b84b3"),
    5:(100,"acb4e2ad05b06b88bff8a2bcdb932286e9fcd5a87e94079447ca66b67b804da6")
}


def writers(stack,dest):
    out={}
    for name,header in PHYSICAL.items():
        f=stack.enter_context((dest/(name+".csv")).open("x",newline=""))
        writer=csv.DictWriter(f,header,lineterminator="\n")
        writer.writeheader()
        out[name]=writer.writerow
    return out


def detailed(hashes):
    return {f:h for f,h in hashes.items() if f!="timing.csv"}


def fingerprint(hashes):
    return sha256("".join(f"{h}  {f}\n" for f,h in sorted(detailed(hashes).items())).encode()).hexdigest()


def emit(out,key,data,stop):
    r=dict(key)
    if stop and key["through"]>=int(stop["time"]):
        r.update(status="price-stopped",reason="invalid limit price",stop_slot=stop["time"])
    else:
        r.update(status="complete",**data)
    return r


def build(root,dest):
    """Check all retained inputs and detailed outputs. Only verified jobs contribute."""
    hashes=run.audit(root,recheck=False)
    shutil.copytree(root/"design",dest/"design")
    shutil.copyfile(HERE/"seeds.txt",dest/"seeds.txt")
    shutil.copyfile(HERE/"study.toml",dest/"study.toml")
    ctx=run.context(root)
    (dest/"context.json").write_text(json.dumps(ctx,sort_keys=True)+"\n")
    with ExitStack() as stack:
        out=writers(stack,dest)
        for receipt in sorted((root/"receipts").glob("*.json")):
            job=run.load(receipt)
            record={k:job.get(k,"") for k in PHYSICAL["jobs"]}
            record.update(job=receipt.stem,tasks=" ".join(job["items"]),receipt_hash=digest(receipt))
            out["jobs"](record)
        saved=set()
        # Continuous paths supply their short endpoints. Stream the normalized
        # cells and degree rows in scientific key order, independent of job order.
        def position(task):
            seed,bc,bs,_,_=v.decode(task)
            return (0 if seed==17 else SEEDS.index(seed)+1, ARMS.index((bc,bs)))
        for ordinal,task in enumerate(sorted(TASKS,key=position),1):
            folder=root/"runs"/task
            s,c,b,h,mode=v.decode(task)
            r=v.check(folder,task)
            stop=r["stop"]
            out["paths"](dict(r["start"],task=task,closed=len(r["windows"]),
                         status="price-stopped" if stop else "complete",stop_slot=stop["time"] if stop else "",
                         detail_hash=fingerprint(hashes[task])))
            for file,d in sorted(detailed(hashes[task]).items()):
                out["details"](dict(task=task,file=file,sha256=d))
            for name in ("prefixes","timing"):
                for m in r[name] if name=="prefixes" else rows(folder/"timing.csv"):
                    out[name](dict(m,task=task))
            if s not in saved:
                for m in rows(folder/"orders.csv"):
                    out["orders"](dict(m,seed=s))
                saved.add(s)
            if stop:
                out["stops"](dict(stop,task=task))
            if r["ordinary"]:
                out["ordinary"](dict(r["ordinary"],task=task))
            if mode==("long" if extended(s,(c,b)) else "short"):
                for j,t in enumerate(range(PERIOD,h+1,PERIOD)):
                    key=dict(seed=s,BC=c,BS=b,through=t)
                    ok=j<len(r["windows"])
                    out["windows"](emit(out,key,r["windows"][j] if ok else {},stop))
                    if t in STEPS:
                        out["endpoints"](emit(out,key,r["levels"][j] if ok else {},stop))
                    if ok:
                        for category in v.CATEGORIES:
                            out["cells"](dict(key,**dict(zip(v.DIMS,category)),**r["cells"][j][category]))
                        for bucket,g in r["bands"][j].items():
                            out["degree"](dict(key,bucket=bucket,**g))
            if ordinal%100==0:
                print("Verified details",ordinal,"of",len(TASKS),flush=True)
    scientific(dest)
    analyze.build(dest,dest/"summary")


def records(dest,name):
    path=dest/(name+".csv")
    with path.open(newline="") as stream:
        require(next(csv.reader(stream))==PHYSICAL[name],"Schema",name)
    yield from rows(path)


def input_checks(dest):
    ctx=json.loads((dest/"context.json").read_text())
    for name in ("study.toml","seeds.txt"):
        require(digest(dest/name)==digest(HERE/name),"Design",name)
    local=run.context(dest)
    require(dict(ctx,python=local["python"])==local and ctx["design"]==DIGEST,"Source or design mismatch")
    template,registry,degrees=opening.inputs(dest/"design")
    orders=defaultdict(list)
    for r in records(dest,"orders"):
        orders[int(r.pop("seed"))].append(r)
    require(orders.keys()=={17,*SEEDS},"Order seeds")
    donors={}
    for s,items in orders.items():
        require(len(items)==100,"Order count",s)
        oh,raw,_=opening.reconstruct(items,degrees,2,2)
        reg=opening.registry_hash(registry,[int(r["owner"]) for r in items])
        donors[s]=(oh,raw,reg)
    return template,donors


def physical(dest,template,donors):
    paths=keyed(records(dest,"paths"),lambda r:r["task"],TASKS,"paths")
    details=defaultdict(dict)
    for r in records(dest,"details"):
        data=details[r["task"]]
        require(r["file"] not in data and v.HASH.fullmatch(r["sha256"]),"Detail hash")
        data[r["file"]]=r["sha256"]
    require(details.keys()==paths.keys(),"Detail coverage")
    rejected={k for k,p in paths.items() if p["status"]=="price-stopped"}
    stops=keyed(records(dest,"stops"),lambda r:r.pop("task"),rejected,"stops")
    controls=set()
    shared={}
    for task,p in paths.items():
        s,c,b,h,mode=v.decode(task)
        require((s,c,b,h,101,100)==tuple(int(p[k]) for k in opening.START[:6]),"Path key",task)
        v.schema({k:p[k] for k in opening.START},opening.START)
        cfg=sha256(opening.config(template,s,c,b,h)).hexdigest()
        require(cfg==p["config_hash"]==details[task]["config.toml"] and
                opening.fundamental_hash(h)==p["fundamental_hash"] and
                p["graph_hash"]==INPUTS["network_D.csv"] and
                p["detail_hash"]==fingerprint(details[task]),"Effective input or detail",task)
        require(donors[s]==(p["order_hash"],p["raw_hash"],p["registry_hash"]),"Donor",task)
        signature=(p["price_tail"],p["owner_tail"],p["agent_hash"],p["tie_hash"],details[task]["orders.csv"])
        require(shared.setdefault(s,signature)==signature,"Different seeded inputs",task)
        wanted={"accounts.csv","config.toml","examples.csv","flow.csv","market.csv","orders.csv",
                "owner.csv","prefix.csv","start.csv"}
        if task in stops:
            f=stops[task]
            v.rejection(f,s,h)
            require(p["stop_slot"]==f["time"] and p["closed"]==f["closed"],"Failure boundary")
            wanted.update(["stop.csv","error.txt"])
        else:
            require(p["status"]=="complete" and not p["stop_slot"] and int(p["closed"])*PERIOD==h,
                    "Unexpected incomplete path",task)
            rank=SEEDS.index(s)+1 if s in SEEDS else 0
            if rank in VALIDATION["ordinary_short" if h==72000 else "ordinary_long"]:
                controls.add(task)
                wanted.add("ordinary.csv")
                if rank==1 and h==72000:
                    wanted.add("exports.csv")
        require(details[task].keys()==wanted,"Scientific files",task)
        if mode=="repeat":
            require(details[task]==details[task_id(s,(c,b),h,"short")],"Reverse repeat",task)
    ordinary=keyed(records(dest,"ordinary"),lambda r:r["task"],controls,"ordinary")
    prefixes=keyed(records(dest,"prefixes"),lambda r:(r.pop("task"),int(r["through"])),
        ((task,w*PERIOD) for task,p in paths.items() for w in range(1,int(p["closed"])+1)), "prefixes")
    inputs={}
    for (task,t),p in prefixes.items():
        s,c,b,h,mode=v.decode(task)
        v.schema(p,[*v.PREFIX,"owner_source_hash"])
        mark=tuple(p[k] for k in ("sources","cancel_attempts","source_hash","owner_source_hash"))
        require(inputs.setdefault((s,t),mark)==mark,"Exogenous source disagreement",task,t)
        if mode=="pilot" and t==72000:
            require(int(p["sources"])==17873,"Pilot sources")
    for task,r in ordinary.items():
        p=prefixes[task,int(r["clock"])]
        require(r["clock"]==paths[task]["horizon"] and all(r[k]==p[k] for k in v.STATE),
                "Ordinary disagreement",task)
        if "exports.csv" in details[task]:
            require(all(v.HASH.fullmatch(r[k]) for k in v.EXPORT[:2]) and
                    all(int(r[k])>0 for k in v.EXPORT[2:]),"Exports")
        else:
            require(not any(r[k] for k in v.EXPORT),"Extra exports")
    for task,p in paths.items():
        s,c,b,h,mode=v.decode(task)
        if mode=="pilot":
            continue
        canonical=task_id(s,(c,b),STEPS[-1],"long") if extended(s,(c,b)) else task_id(s,(c,b),STEPS[0],"short")
        if task==canonical:
            continue
        failure=stops.get(canonical)
        if failure and int(failure["time"])<=h:
            require(stops.get(task)==failure,"Independent failure replay",task)
        else:
            require(task not in stops,"Unexpected rejection",task)
        for t in range(PERIOD,1+int(p["closed"])*PERIOD,PERIOD):
            require(prefixes[task,t]==prefixes[canonical,t],"Prefix disagreement",task,t)
    return paths,prefixes,stops


def reference(endpoints,prefixes,stops):
    for b,(count,expected) in SYMMETRIC.items():
        lines=[]
        for s in SEEDS:
            t=STEPS[0]
            key=(s,b,b,t)
            label=task_id(s,(b,b),t,"short")
            if b==5000 and s in v.KNOWN:
                f=stops[label]
                require(f["origin"]=="follower" and
                        (int(f["time"]),int(f["owner"]),float(f["raw"]))==v.KNOWN[s],"IIb failure")
                continue
            r=endpoints[key]
            p=prefixes[label,t]
            require(r["status"]=="complete","Missing IIb overlap",key)
            values=[s,b,b,*(r[k] for k in ("sources","followers","Q","U","A","X","financial")),
                    p["mid_hash"],p["event_hash"]]
            lines.append(",".join(map(str,values))+"\n")
        actual=sha256("".join(lines).encode("ascii")).hexdigest()
        require((len(lines),actual)==(count,expected),"IIb overlap",b,len(lines),actual)
        print("IIb",b,len(lines),actual)


def key(r):
    return tuple(int(r[k]) for k in KEY)


def scientific(dest):
    paths,prefixes,stops=physical(dest,*input_checks(dest))
    ends=list((s,c,b,t) for s in SEEDS for c,b in ARMS for t in (STEPS if extended(s,(c,b)) else STEPS[:1]))
    endpoints=keyed(records(dest,"endpoints"),key,ends,"endpoints")
    windows=keyed(records(dest,"windows"),key,((s,c,b,h) for s,c,b,t in ends
                  for h in range(t-STEPS[0]+PERIOD,t+1,PERIOD)),"windows")
    require(len(windows)==5900 and len(endpoints)==1475,"Key count")
    cells=iter(records(dest,"cells"))
    degree=iter(records(dest,"degree"))
    for s in SEEDS:
        for c,b in ARMS:
            length=STEPS[-1] if extended(s,(c,b)) else STEPS[0]
            task=task_id(s,(c,b),length,"long" if length>STEPS[0] else "short")
            f=stops.get(task)
            total=Counter()
            pending=0
            panel=[]
            for h in range(PERIOD,length+1,PERIOD):
                k=s,c,b,h
                r=windows[k]
                eligible=[r]+([endpoints[k]] if h in STEPS else [])
                if f and h>=int(f["time"]):
                    for row in eligible:
                        require(row["status"]=="price-stopped" and row["reason"]=="invalid limit price"
                                and row["stop_slot"]==f["time"] and not any(row[name] for name in MEASURES),
                                "Unverified observation",k)
                    continue
                for row in eligible:
                    require(row["status"]=="complete" and not row["reason"] and not row["stop_slot"],
                            "False loss",k)
                    require(0<=int(row["repeat"])<=int(row["ever"])<=min(1000,int(row["financial"])),
                            "Binding count",k)
                    require(bool(int(row["financial"]))==bool(row["first_bind"])==bool(row["earliest_bind"]),
                            "Conditional binding time",k)
                    if row["first_bind"]:
                        require((h-PERIOD if row is r else 0)<int(row["earliest_bind"])<=float(row["first_bind"])<=h,
                                "Binding time",k)
                values={}
                for category in v.CATEGORIES:
                    cell=next(cells)
                    require(key(cell)==k and tuple(cell[d] for d in v.DIMS)==category,"Cell key",k)
                    values[category]={name:int(cell[name]) for name in v.CELL}
                    require(min(values[category].values())>=0,"Negative count")
                counts=v.aggregate(values)
                degree_total=Counter()
                for bucket in v.GROUPS:
                    g=next(degree)
                    require(key(g)==k and g["bucket"]==bucket,"Degree key",k)
                    qty={name:int(g[name]) for name in v.BY_DEGREE}
                    require(min(qty.values())>=0 and qty["financial"]<=qty["attempts"],"Degree values",k)
                    degree_total.update(qty)
                    if bucket=="20+":
                        counts.update({"hub_"+name:x for name,x in qty.items()})
                require(all(degree_total[name]==counts[name] for name in v.BY_DEGREE),"Degree sum")
                counts.update({name:int(r[name]) for name in ("cancel_attempts","cancelled")})
                require(0<=counts["cancelled"]<=counts["cancel_attempts"],"Cancel count")
                require(all(counts[name]==int(r[name]) for name in v.TOTALS),"Incoming flow total",k)
                total.update(counts)
                p=prefixes[task,h]
                v.messages({name:p[name] for name in v.PREFIX},total,h//PERIOD)
                require(p["accounts_hash"]==r["accounts_hash"] and
                        pending+counts["sends"]==counts["followers"]+int(p["pending_followers"]),
                        "Pending followers or holdings",k)
                pending=int(p["pending_followers"])
                resources.check(r,c,b)
                panel.append(r)
                if h in STEPS:
                    e=endpoints[k]
                    require(all(int(e[name])==total[name] for name in v.TOTALS),"Cumulative flow",k)
                    for name,val in resources.combine(panel).items():
                        require(e[name]==("" if val is None else str(val)),"Cumulative market or resources",k,name)
                    resources.check(e,c,b,h)
    require(next(cells,None) is None and next(degree,None) is None,"Surplus strata")
    reference(endpoints,prefixes,stops)
    completed=Counter(r["status"] for r in endpoints.values())
    print("Cumulative",completed,"windows",Counter(r["status"] for r in windows.values()))
    return paths


def compact(dest):
    paths=scientific(dest)
    with tempfile.TemporaryDirectory() as tmp:
        analyze.build(dest,Path(tmp))
        require(files(Path(tmp))==files(dest/"summary"),"Summary disagreement")
    print("Offline verification passed",len(paths),"physical records")


def compare(root,dest,tasks):
    evidence=run.audit(root,tasks)
    paths={p["task"]:p for p in records(dest,"paths")}
    saved={(r["task"],int(r["through"])):r for r in records(dest,"prefixes")}
    for task in tasks:
        require(fingerprint(evidence[task])==paths[task]["detail_hash"],"Detail discrepancy",task)
        for p in v.check(root/"runs"/task,task)["prefixes"]:
            require(dict(p,task=task)==saved[task,int(p["through"])],"Checkpoint discrepancy",task)
        print("Matched detailed regeneration",task)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode",choices=("full","compact","compare"))
    parser.add_argument("path",type=Path)
    parser.add_argument("--write",action="store_true")
    parser.add_argument("--reference",type=Path)
    parser.add_argument("--select",nargs="+")
    args=parser.parse_args()
    root=args.path.resolve()
    if args.mode=="compact":
        compact(root)
    elif args.mode=="compare":
        require(args.reference and args.select,"Specify reference and IDs")
        compare(root,args.reference,args.select)
    else:
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            dest=Path(tmp)/"compact"
            dest.mkdir()
            build(root,dest)
            if args.write:
                require(not (root/"compact").exists(),"Existing compact output")
                dest.rename(root/"compact")
            else:
                require(files(root/"compact")==files(dest),"Rebuilt evidence differs")
            print("Full verification passed")


if __name__=="__main__":
    main()
