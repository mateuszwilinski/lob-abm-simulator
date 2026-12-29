"""Reconcile one freshly generated physical record before publication or reduction."""
from collections import Counter, defaultdict
import csv
from hashlib import sha256
from itertools import product
import math
from pathlib import Path
import re
from statistics import median
import struct
import sys

from design import TASKS, SEEDS, VALIDATION, PERIOD
import resources
import opening
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from funding_dynamics.audit import (FLOW, COMMON, ORIGINS, OWNERS, ADMISSION, SIDES, check_flow,
                                    check_examples, keyed, require)
from opening_study.audit import rows
from paired_funding.extract import check_activity, GROUPS

HASH = re.compile(r"[0-9a-f]{64}")
STATE = ("last_id highest_id live book_hash owners_hash accounts_hash queued pending_followers "
         "processed queue_hash events tie_hash mid_hash event_hash").split()
PREFIX = ["through", *STATE, *("model_hash source_hash sources cancel_attempts trace_hash sign_hash "
          "peak enqueued contested full_checks owner_checks touched_checks").split()]
EXPORT = "mid_csv event_csv mid_bytes event_bytes".split()
STOP = ("time attempted_id owner origin sender side bid ask anchor size_z price_z raw ticks exception "
        "ordinary_match closed processed prefix_hash book_hash").split()
CELL = [*FLOW,"no_depth","financial_suppressed","financial_reduced"]
DIMS = ("origin","kind","side")
CATEGORIES = list(product(ORIGINS,("limit","market"),SIDES))
BY_DEGREE = ("attempts","financial","sends")
EXTRA = ["sources","followers","source_X","follower_X","buy_submitted","buy_A","buy_X",
         "cancel_attempts","cancelled",*("hub_"+k for k in BY_DEGREE)]
TOTALS = [*CELL,*EXTRA]
BIND = ["ever","repeat","first_bind","earliest_bind"]
ANCHORS = {(17,5000):(17873,213716,531960,0), (17,100):(17873,92037,253176,3224),
           (17,5):(17873,14912,43502,18355), (20813,5000):(17902,211856,548450,0),
           (20813,100):(17902,107744,293050,2906), (20813,5):(17902,15074,43878,18215)}
KNOWN = {5946:(66627,1,-1.4946945875091675),71667:(38158,759,-0.05670752640472987)}


def decode(task):
    s,c,b,h,mode=task.split("-")
    return int(s),int(c),int(b),int(h),mode


def schema(r, fields):
    require(r.keys()==set(fields),"Record schema",r.keys() ^ set(fields))
    for k in fields:
        if k.endswith(("_hash","_csv")):
            require(HASH.fullmatch(r[k]),"Invalid digest",k)


def one(file, fields):
    r,=rows(file)
    schema(r,fields)
    return r


def rejection(f,s,h):
    schema(f,STOP)
    t,i,q,sender,done=(int(f[k]) for k in ("time","owner","ticks","sender","closed"))
    bid,ask,anchor,z,raw=(float(f[k]) for k in ("bid","ask","anchor","price_z","raw"))
    mid=(bid+ask)/2
    require(all(math.isfinite(x) for x in (anchor,z,raw,float(f["size_z"]))) and
            all(math.isnan(x) or 0<x<math.inf for x in (bid,ask)) and
            anchor==(100 if math.isnan(mid) else mid) and raw==anchor+2*z and q==round(raw/.01)
            and (raw<=0 or q==0) and 1<=t<=h and done==(t-1)//PERIOD and
            f["side"] in SIDES and i in OWNERS and 0<=sender<=1000 and sender!=i and
            f["origin"]==("source" if not sender else "follower") and
            f["exception"]=="ArgumentError" and f["ordinary_match"]=="1" and
            int(f["attempted_id"])>101 and int(f["processed"])>=0, "Invalid stop",s,f)


def messages(p,totals,w):
    schema(p,PREFIX)
    x={k:int(p[k]) for k in PREFIX if not k.endswith("_hash")}
    require(min(x.values())>=0 and x["through"]==w*PERIOD and
            x["full_checks"]==1+w and x["owner_checks"]==x["touched_checks"]+1000*(w+1) and
            x["last_id"]==101+totals["attempts"] and x["last_id"]>=x["highest_id"]>=100 and
            x["sources"]==totals["sources"] and x["cancel_attempts"]==totals["cancel_attempts"]
            and x["processed"]==totals["attempts"]+x["cancel_attempts"]+totals["fills"]
            and x["events"]==totals["submitted"]+totals["cancelled"]+totals["fills"]
            and x["peak"]>=x["queued"]==3000+x["pending_followers"]
            and x["processed"]+x["queued"]==x["enqueued"] and x["contested"]<=x["processed"]
            and totals["sends"]==totals["followers"]+x["pending_followers"],"Prefix counters",w)


def flows(folder,n):
    keys=product(map(str,range(1,n+1)),ORIGINS,("limit","market"),SIDES,("0","1"),("0","1"),ADMISSION)
    dims=("window",*DIMS,"low","no_depth","admission")
    raw=keyed(rows(folder/"flow.csv"),lambda r:tuple(r[k] for k in dims),keys,"flow")
    check_examples(folder,raw,True)
    windows=[defaultdict(Counter) for _ in range(n)]
    for (w,o,k,d,low,empty,admission),r in raw.items():
        cell=check_flow(r,True)
        cell["financial_suppressed"]=cell["financial"] if admission=="suppressed" else 0
        cell["financial_reduced"]=cell["financial"] if admission=="reduced" else 0
        windows[int(w)-1][o,k,d].update(cell)
    return windows


def aggregate(cells):
    require(cells.keys()==set(CATEGORIES),"Missing cell")
    counts=Counter()
    for (o,k,d),r in cells.items():
        check_activity(r,True)
        require(r["financial_suppressed"]+r["financial_reduced"]==r["financial"]
                and not r["inventory" if d=="buy" else "cash"] and not r["E" if k=="limit" else "L"]
                and (k=="market" and d=="buy" or r["Q"]==r["U"]), "Cell totals")
        counts.update(r)
        counts[o+"s"]+=r["attempts"]
        counts[o+"_X"]+=r["X"]
        if d=="buy":
            for name in ("submitted","A","X"):
                counts["buy_"+name]+=r[name]
    return counts


def binding(counts,first):
    return dict(ever=len(first),repeat=sum(x>1 for x in counts.values()),
                first_bind=median(first.values()) if first else None,
                earliest_bind=min(first.values(),default=None))


def owners(folder,n,degrees,cells):
    """Stream windows in owner order. Cumulative repeated binding counts distinct traders."""
    buckets={i:next(name for name,(lo,hi) in GROUPS.items() if lo<=d<=hi) for i,d in degrees.items()}
    keys=[*COMMON,"cancel_attempts","cancelled","no_depth"]
    running,initial=Counter(),{}
    with (folder/"owner.csv").open(newline="") as f:
        data=csv.reader(f)
        header=next(data)
        require(header==["owner","degree","window","origin",*COMMON[:-1],"first_bind","last_bind",
                         "sends","cancel_attempts","cancelled","no_depth"],"Owner columns")
        for w in range(1,n+1):
            subtotal={o:Counter() for o in ORIGINS}
            groups={g:Counter() for g in GROUPS}
            hits,first=Counter(),{}
            source=sha256()
            for i,o in product(OWNERS,ORIGINS):
                r=next(data)
                require(len(r)==len(header) and r[:4]==[str(i),str(degrees[i]),str(w),o],"Owner order")
                a,b=r[16:18]
                values=list(map(int,r[4:16]+r[18:]))
                c=dict(zip(keys,values,strict=True))
                require(min(values)>=0 and c["X"]<=c["A"]<=c["U"]<=c["Q"] and
                        c["A"]==c["X"]+c["L"]+c["E"] and c["positive"]<=c["submitted"]<=c["attempts"]<=c["Q"]
                        and c["cancel_attempts"]>=c["cancelled"] and (o=="source" or c["cancel_attempts"]==0)
                        and c["financial"]+c["no_depth"]<=c["attempts"] and
                        bool(c["financial"])==(c["U"]>c["A"]),"Owner totals",w,i)
                if c["financial"]:
                    require((w-1)*PERIOD<int(a)<=int(b)<=w*PERIOD,"First binding")
                    first[i]=min(first.get(i,int(a)),int(a))
                    hits[i]+=c["financial"]
                else:
                    require(not a and not b,"Unexpected binding")
                if o=="source":
                    source.update(struct.pack("<qqq",c["attempts"],c["Q"],c["cancel_attempts"]))
                subtotal[o].update(c)
                for k in BY_DEGREE:
                    groups[buckets[i]][k]+=c[k]
            for o,c in subtotal.items():
                for k in (*COMMON,"no_depth"):
                    require(c[k]==sum(v[k] for key,v in cells[w-1].items() if key[0]==o),"Owner flow",w,o,k)
            for i,t in first.items():
                initial.setdefault(i,t)
            running.update(hits)
            yield (groups,binding(hits,first),binding(running,initial),source.hexdigest(),
                   {k:subtotal["source"][k] for k in ("cancel_attempts","cancelled")})
        require(next(data,None) is None,"Extra owner row")


def check(folder,task):
    require(task in TASKS,"Unknown job",task)
    s,c,b,h,mode=decode(task)
    root=next(p for p in folder.parents if (p/"design").is_dir())
    start,commitments,degrees=opening.check(folder,s,c,b,h,root/"design")
    stop=None
    n=h//PERIOD
    if (folder/"stop.csv").exists():
        stop=one(folder/"stop.csv",STOP)
        rejection(stop,s,h)
        n=int(stop["closed"])
        message=(folder/"error.txt").read_text().strip()
        require(message.startswith(("ArgumentError: Limit price must be finite and positive",
                                    "ArgumentError: Rounded price must be finite and positive")) and
                message.endswith(f"(seed={s}, time={stop['time']}, owner={stop['owner']}, raw={stop['raw']}, tick=0.01)"),
                "Price error detail")
    if s in KNOWN and c==b==5000:
        require(stop and stop["origin"]=="follower" and
                (int(stop["time"]),int(stop["owner"]),float(stop["raw"]))==KNOWN[s],"Known rejection")
    prefixes=list(rows(folder/"prefix.csv")) if n else []
    require(len(prefixes)==n and (n or (folder/"prefix.csv").stat().st_size==0),"Checkpoint coverage")
    cells=flows(folder,n)
    windows,levels=resources.read(folder,c,b,n,commitments)
    total=Counter()
    pending=0
    bands=[]
    for j,(group,win,cum,digest,extra) in enumerate(owners(folder,n,degrees,cells)):
        bands.append(group)
        p=prefixes[j]
        current=aggregate(cells[j])
        current.update(extra)
        current.update({"hub_"+k:group["20+"][k] for k in BY_DEGREE})
        total.update(current)
        messages(p,total,j+1)
        require(current["sends"]+pending==current["followers"]+int(p["pending_followers"])
                and p["accounts_hash"]==windows[j]["accounts_hash"],"Pending or balances")
        pending=int(p["pending_followers"])
        p["owner_source_hash"]=digest
        windows[j].update(current,**win)
        levels[j].update(total,**cum)
    if c==b and (s,c) in ANCHORS:
        require(n>=4 and tuple(levels[3][k] for k in ("sources","followers","X","financial"))==ANCHORS[s,c],
                "Anchor",task)
    rank=SEEDS.index(s)+1 if s in SEEDS else 0
    ordinary=None
    needed=rank in VALIDATION["ordinary_short" if h==72000 else "ordinary_long"] and not stop
    require(bool(needed)==(folder/"ordinary.csv").exists(),"Ordinary coverage")
    if needed:
        export=rank==1 and h==72000
        ordinary=one(folder/"ordinary.csv",["clock",*STATE,*(EXPORT if export else [])])
        require(int(ordinary["clock"])==h and all(ordinary[k]==prefixes[-1][k] for k in STATE),
                "Ordinary disagreement")
        if export:
            actual=one(folder/"exports.csv",EXPORT)
            require(all(actual[k]==ordinary[k] for k in EXPORT) and
                    min(int(actual[k]) for k in EXPORT[2:])>0,"Export disagreement")
    return dict(start=start,stop=stop,ordinary=ordinary,prefixes=prefixes,windows=windows,levels=levels,
                cells=cells,bands=bands)
