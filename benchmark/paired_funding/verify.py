"""Two offline modes. The full audit also rebuilds compact evidence from retained tables."""
import argparse
import csv
import json
from pathlib import Path
import shutil
import tempfile
import tomllib

import analyze
import check_opening
import extract
import run
from design import BLOCKS, DIGEST, HERE, PILOT, SPEC
from opening_study.run import files, require, digest
from opening_study.audit import rows, check

ORDINARY_FIELDS = run.COMPARISON_FIELDS | {"path", "model_hash"}
AUDIT_FIELDS = run.STATE_FIELDS | {"model_hash"}

ANCHORS = {
    "generous": (213716,0,44023,487937),
    "intermediate": (92037,3224,43014,210162),
    "five": (14912,18355,24347,19155),
    "unrestricted": (234420,0,43101,553086),
}


def write(path, data):
    with path.open("x", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(data[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(data)


def pilot_checks(records):
    require([r["run_id"] for r in records] == SPEC["validation"]["pilot"], "Pilot list")
    for r in records:
        name = r["run_id"]
        if name.startswith("17-100-"):
            arm = name.split("-")[2]
            check(r, sources=17873)
            require(tuple(map(int,(r["followers"],r["financial"],r["source_X"],r["follower_X"])))==
                    ANCHORS[arm], "Pilot regression")
            if arm=="intermediate":
                check(r, hubs=53, hub_attempts=20696, hub_financial=2229)
            if arm=="generous":
                check(r,mid_hash="a9de262a04c6ed907f5795d51db01f2eddead61a97db8ec5f1ceef78cefe07de",
                      event_csv="4be8fe8838e42ffe53be4c9340823e11870bf2420e34505a5b019227ad1872c4",
                      mid_csv="3a601df2772a6db045fd12b8e127c4f92b4fa0554da55f38c69ded9bdc908d24")


def regression(root, dest):
    records = []
    for path in run.pilots():
        folder = root/path
        m, = rows(folder/"metrics.csv")
        old = folder/"IIa"
        data = run.match_csv(folder)
        require(data==run.match_csv(old),"IIa ordinary mismatch")
        saved = tomllib.loads((old/"run_meta.toml").read_text())
        require(all(str(v)==m.get(k,data.get(k)) for k,v in saved.items()),"IIa audit mismatch")
        for table in set(extract.DETAILS)-{"metrics.csv"}:
            require(digest(old/table)==digest(folder/table),"IIa diagnostics mismatch")
        totals = dict(source=0,follower=0)
        hubs, attempts, constrained = set(),0,0
        for r in rows(folder/"owner.csv"):
            totals[r["origin"]] += int(r["X"])
            if int(r["degree"])>=20:
                hubs.add(r["owner"])
                attempts += int(r["attempts"])
                constrained += int(r["financial"])
        records.append(dict(m,source_X=totals["source"],follower_X=totals["follower"],hubs=len(hubs),
                            hub_attempts=attempts,hub_financial=constrained,mid_csv=data["mid_csv"],
                            event_csv=data["event_csv"],details_hash=extract.details_hash(folder)))
    write(dest/"pilots.csv",records)
    pilot_checks(list(rows(dest/"pilots.csv")))


def validation(root, manifest, dest):
    records = []
    for path,(name,pin,kind) in {**run.plan(manifest), **run.controls(manifest)}.items():
        if kind=="pair":
            data = run.match_csv(root/path,pin)
            m, = rows(root/path/"metrics.csv")
            require(all(data[k]==m.get(k) for k in run.STATE_FIELDS),"Ordinary/audit disagreement")
            records.append(dict(path=path,**data,model_hash=m["model_hash"]))
    write(dest/"ordinary.csv",records)


def check_validation(compact, manifest):
    expected = {**run.plan(manifest), **run.controls(manifest)}
    expected = [k for k,v in expected.items() if v[2]=="pair"]
    records = list(rows(compact/"ordinary.csv"))
    fields = records[0].keys() if records else set()
    require(fields == ORDINARY_FIELDS, f"ordinary.csv schema mismatch {sorted(fields ^ ORDINARY_FIELDS)}")
    require([r["path"] for r in records]==expected,"Ordinary coverage")
    lookup = {run.names(r):r for r in manifest}
    paths = {r["run_id"]:r for r in rows(compact/"runs.csv")}
    outputs = {}
    for r in records:
        start = lookup[r["path"].split("/")[1]]
        uid = start["run_id"]
        require(r["identity"]==start["identity"] and
                all(paths[uid].get(k)==r[k] for k in AUDIT_FIELDS),"Validation mismatch")
        pair = tuple(r[k] for k in ("mid_bytes","event_bytes","mid_csv","event_csv"))
        require(pair==outputs.setdefault(uid,pair) and all(int(x)>0 for x in pair[:2]) and
                all(len(h)==64 for h in pair[2:]), "Validation exports")


def build(root,dest):
    ctx = run.context(root)
    complete = run.validate(root,ctx)
    manifest = run.read_manifest(root,BLOCKS,ctx)
    tasks = run.plan(manifest)
    require(complete=={**tasks,**run.starts(BLOCKS),**run.controls(manifest),**run.pilots()},
            "Receipt coverage or arguments")
    run.check_repeats(root,manifest)
    for s,v in BLOCKS:
        check_opening.check(root,root/f"starts/{s}-{v}",s,v)
    print("Verified openings, receipts and repeat checks",flush=True)
    for k in PILOT["inputs"]:
        shutil.copyfile(root/"design"/k,dest/k)
    for file in ("seeds.txt","study.toml"):
        shutil.copyfile(HERE/file,dest/("IIb-"+file))
    (dest/"context.json").write_text(json.dumps(ctx,sort_keys=True,indent=2)+"\n")
    write(dest/"manifest.csv",[dict(r,status="complete") for r in manifest])
    regression(root,dest)
    validation(root,manifest,dest)
    extract.build({task[0]:root/path for path,task in tasks.items()},dest)
    check_validation(dest,manifest)
    analyze.build(dest,dest/"summary")
    print("Rebuilt",len(manifest),"logical keys and",len(tasks),"distinct paths",flush=True)


def compact(dest):
    ctx = json.loads((dest/"context.json").read_text())
    for k,h in PILOT["inputs"].items():
        require(digest(dest/k)==h,"Input hash "+k)
    for k in ("seeds.txt","study.toml"):
        require(digest(dest/("IIb-"+k))==digest(HERE/k),"Study input hash "+k)
    require(ctx["design"]==DIGEST and ctx["content"]==run.source() and
            ctx["inputs"]==PILOT["inputs"],"Design or Julia source changed")
    manifest = list(rows(dest/"manifest.csv"))
    require(all(r["status"]=="complete" for r in manifest),"Incomplete logical result")
    tasks = run.check_manifest(manifest,BLOCKS,ctx["content"])
    pilot_checks(list(rows(dest/"pilots.csv")))
    check_validation(dest,manifest)
    extract.verify(dest)
    with tempfile.TemporaryDirectory() as tmp:
        analyze.build(dest,Path(tmp))
        require(files(Path(tmp))==files(dest/"summary"),"Recomputed summaries differ")
    print("Compact verification passed",len(manifest),"keys",len(tasks),"paths")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode",choices=("full","compact"))
    parser.add_argument("path",type=Path)
    parser.add_argument("--write",action="store_true",help="Publish new compact evidence after full audit")
    args = parser.parse_args()
    root = args.path.resolve()
    if args.mode=="compact":
        require(not args.write,"Compact verification is read-only")
        compact(root)
        return
    target = root/"compact"
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        stage = Path(tmp)/"compact"
        stage.mkdir()
        build(root,stage)
        if args.write:
            require(not target.exists(),"Use a fresh destination")
            stage.rename(target)
        else:
            require(files(stage)==files(target),"Detailed and compact evidence differ")
    print("Full verification passed")


if __name__=="__main__":
    main()
