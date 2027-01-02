"""Reconcile local streams, or verify portable aggregates without Julia."""
from collections import Counter
import csv
from hashlib import file_digest, sha256
import json
from pathlib import Path
import shutil
import struct
import sys
import tomllib

import reconcile as audit
from reconcile import require, read, write

HERE = Path(__file__).resolve().parent
DESIGN = tomllib.loads((HERE/"design.toml").read_text())
FIELDS = ("mode initial_book initial_accounts initial_owners stop live book_hash owner_hash "
          "account_hash pending processed tie_hash queue_hash last_id highest events submissions "
          "fills X event_hash mid_hash snapshot_hash occurrence_hash first_pending model_hash")
CONTROL = {
    100: (201983,17873,92037,582,276,4275,2866,
          "7eaf7d90a119c5afaa45709aabefd6c5e407390a3ae86575aaf31539ea433c4d"),
    5000: (422751,17873,213716,4098,422,106491,7082,
           "a9de262a04c6ed907f5795d51db01f2eddead61a97db8ec5f1ceef78cefe07de")
}
KINDS = (*audit.KINDS, "CANCEL_ORDER")


def digest(path):
    with path.open("rb") as f:
        return file_digest(f,"sha256").hexdigest()


def records(path, fields=None):
    with path.open(newline="") as stream:
        r = csv.DictReader(stream,strict=True)
        if fields:
            require(r.fieldnames==fields.split(), "Wrong schema", path)
        rows = list(r)
        require(rows and all(None not in x and None not in x.values() for x in rows),
                "Missing data", path)
        return rows


def clocks(raw):
    """Check all outstanding clocks, then pair by family and owner, never global dispatch."""
    inputs = {k:{} for k in KINDS}
    for c in read(raw/"clocks.csv",audit.CLOCK):
        key = c.owner,c.ordinal
        role = inputs[c.kind]
        require(key not in role and c.time==(
            role[c.owner,c.ordinal-1].due if c.ordinal else 0) and c.time<=72000,
            "Clock chain",c)
        role[key] = c
    return inputs


def paired(left,right,dest):
    rows = []
    for k in KINDS:
        a,b = left[k],right[k]
        signature = sha256()
        outstanding = 0
        for key in sorted(a.keys()|b.keys()):
            require(a.get(key)==b.get(key),"Exogenous mismatch",key,a.get(key),b.get(key))
            c = a[key]
            signature.update(struct.pack("<qqqqQQq",c.owner,c.ordinal,c.time,c.due,
                                         c.size_bits,c.price_bits,c.buy))
            outstanding += c.due>72000
        require(outstanding==1000, "Missing terminal clocks",k)
        rows.append(dict(kind=k,initial=1000,matched=len(a)-1000,outstanding=outstanding,
                         differences=0,sha256=signature.hexdigest()))
    write(dest,"pairing",rows)


def compact(case,dest):
    raw = case/"trace/raw"
    audit.build(raw,dest)
    for mode in ("ordinary","trace"):
        src = case/mode
        require(digest(src/"network_D.csv")==audit.GRAPH and
                digest(src/"config.toml")==digest(case/"trace/config.toml"),"Input mismatch")
        for file in ("fingerprints","timing","warm"):
            shutil.copyfile(src/(file+".csv"),dest/(mode+"_"+file+".csv"))
        shutil.copyfile(case/(mode+".json"),dest/(mode+".json"))
        shutil.copyfile(case/(mode+".log"),dest/(mode+".log"))
    shutil.copyfile(case/"trace/config.toml",dest/"config.toml")
    shutil.copyfile(case/"trace/ledger.csv",dest/"ledger.csv")
    for f in ("opening.csv","network.csv"):
        shutil.copyfile(raw/f,dest/f)
    write(dest,"local", (dict(file=f.name,bytes=f.stat().st_size,sha256=digest(f))
                         for f in sorted(raw.glob("*.csv"))))
    return clocks(raw)


def validate(case,seed,b):
    audit.check(case)
    cfg = tomllib.loads((case/"config.toml").read_text())
    reference = tomllib.loads((HERE.parents[1]/"experiments/configs/net_default.toml").read_text())
    reference.update(seed=seed,net="network.csv",tick_size=.01,save_events=True,end_time=72000)
    reference["groups"][0].update(shares=b,money=float(100*b))
    require(cfg==reference and digest(case/"network.csv")==audit.GRAPH,"Wrong design",case)
    ordinary,capture = records(case/"ordinary_fingerprints.csv",FIELDS)
    trace, = records(case/"trace_fingerprints.csv",FIELDS)
    require([x["mode"] for x in (ordinary,capture,trace)]==["ordinary","capture","trace"]
            and ordinary["model_hash"]=="unobserved" and len(bytes.fromhex(trace["model_hash"]))==32,
            "Wrong comparison")
    for key in FIELDS.split()[1:]:
        require(trace[key]==capture[key] and
                (key=="model_hash" or trace[key]==ordinary[key]),"Fingerprint mismatch",case,key)
    ledger, = records(case/"ledger.csv")
    exchange, = records(case/"exchange.csv")
    s, = records(case/"summary.csv")
    for key in ("events","book_hash","account_hash","event_hash"):
        require(ledger[key]==trace[key],"Mirror mismatch",key)
    for key in ("processed","events","live","event_hash"):
        require(exchange[key]==trace[key],"Stream mismatch",key)
    require(ledger["peak"]==exchange["peak"] and ledger["funded_claims"]==s["fills"] and
            ledger["unrestricted_updates"]=="0" and ledger["opening_hash"]==trace["initial_accounts"]
            and trace["submissions"]==s["submitted"] and trace["fills"]==s["fills"] and
            trace["X"]==s["X"] and trace["pending"]==exchange["remaining"] and
            int(trace["last_id"])==101+int(s["attempts"]) and trace["stop"]=="72000"
            and int(trace["first_pending"])>72000,"Totals",case)
    if seed==17:
        actual = (int(trace["processed"]),*(int(s[k]) for k in
            "sources followers pending open_roots open_followers largest".split()),trace["mid_hash"])
        require(actual==CONTROL[b],"Seed 17 comparison",actual,CONTROL[b])
    for mode in ("ordinary","trace"):
        job = json.loads((case/(mode+".json")).read_text())
        require(job["status"]=="complete" and job["exit_code"]==0 and job["peak_rss_bytes"]>0,
                "Incomplete process",case,mode)
        for stage in ("timing","warm"):
            times=records(case/(mode+"_"+stage+".csv"))
            require({r["mode"] for r in times}==({"ordinary","capture"} if mode=="ordinary"
                    else {"trace"}) and any(r["phase"]=="simulation" for r in times),"Timing",case)
    return dict(seed=seed,B=b,processed=exchange["processed"],**s)


def check_pairing(pair,cases):
    both=records(pair/"pairing.csv","kind initial matched outstanding differences sha256")
    require(tuple(x["kind"] for x in both)==KINDS and all(x["differences"]=="0" and
            x["initial"]==x["outstanding"]=="1000" and len(bytes.fromhex(x["sha256"]))==32
            for x in both),"Role agreement")
    for case in cases:
        seed,b = case["seed"],case["B"]
        sub = pair/f"b{b}"
        # Every dispatched source has a root, even after a veto. Count cancel
        # clocks that fired even if their owner had no live order to cancel.
        counts = Counter(r.kind for r in read(sub/"roots.csv",audit.ROOT))
        exchange, = read(sub/"exchange.csv",audit.EXCHANGE)
        expected = {role:counts[kind] for role,kind in audit.KINDS.items()}
        expected["CANCEL_ORDER"] = exchange.cancel_attempts
        for row in both:
            role,observed = row["kind"],row["matched"]
            require(observed==str(expected[role]),
                    f"Pairing mismatch seed={seed} B={b} role={role} "
                    f"expected={expected[role]} observed={observed}")
        require(sum(int(x["matched"]) for x in both[:2])==int(case["sources"]) and
                int(case["processed"])==sum(int(x["matched"]) for x in both)
                +int(case["followers"])+int(case["fills"]),"Exogenous counts")


def study(dest,scope,raw=None):
    require(scope in ("all","seed17"),"Expected all or seed17")
    seeds = DESIGN["seeds"] if scope=="all" else DESIGN["seeds"][:1]
    require(DESIGN["seeds"]==[17,20813] and DESIGN["shares"]==[100,5000],"Unexpected design")
    if raw:
        dest.mkdir()
    results=[]
    for seed in seeds:
        pair = dest/f"s{seed}"
        if raw:
            pair.mkdir()
        signals,starts = [],[]
        for b in DESIGN["shares"]:
            sub = pair/f"b{b}"
            if raw:
                print("Streaming",seed,b,flush=True)
                signals.append(compact(raw/f"s{seed}-b{b}",sub))
            results.append(validate(sub,seed,b))
            starts.append(digest(sub/"opening.csv"))
        require(starts[0]==starts[1],"Opening assignment or FIFO changed",seed)
        if raw:
            paired(*signals,pair)
        check_pairing(pair,results[-2:])
    if raw:
        write(dest,"runs",results)
    require(records(dest/"runs.csv")==[{k:str(v) for k,v in x.items()} for x in results],
            "Combined totals")
    print("Verified",len(results),"D paths and",len(seeds),"paired input comparisons")


if __name__=="__main__":
    if len(sys.argv) not in (3,4):
        sys.exit("verify.py COMPACT_DIRECTORY all|seed17 [RAW_DIRECTORY]")
    study(Path(sys.argv[1]),sys.argv[2],Path(sys.argv[3]) if len(sys.argv)==4 else None)
