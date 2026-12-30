"""One writer, fresh external output, one Julia worker at a time."""
import argparse
import json
import os
from pathlib import Path
import sys
import tempfile
import time

from variant import ROOT, copy_variant
import analyze

sys.path.insert(0, str(ROOT/"benchmark"))
from asymmetric_funding.run import guard, LIMIT

HERE = Path(__file__).resolve().parent
STUDY = HERE.relative_to(ROOT)


def jobs(scope):
    small = [f"{d}-17-{p}" for d in analyze.SMALL for p in analyze.PLAN["small"]["policies"]]
    if scope == "small":
        return [small[:1]]
    large = [[f"F-{s}-{p}" for p in analyze.POLICIES] for s in analyze.SEEDS]
    if scope == "seed17":
        return large[:1]
    # Keep both funding policies for a seed in a process. Seed 17 also has
    # ordinary, capture-only and warm-up runs. All states are fresh.
    return [small, large[0]] + [sum(large[i:i+3], []) for i in range(1,len(large),3)]


def launch(out, sources, task, rule, names, flags, hint, number):
    root, digest = sources[rule]
    staging = out/f"batch-{number:03}"
    staging.mkdir()
    script = str(STUDY/(task+".jl"))
    cmd = ["julia", "--startup-file=no", "--threads=1", "--heap-size-hint="+hint,
           "--project="+str(root), str(root/script), rule, digest]
    if names:
        cmd.extend([str(staging), *names])
    record = dict(batch=number, task=task, rule=rule, names=names, hint=hint,
                  timeout_s=300, rss_limit_bytes=LIMIT)
    log = out/"jobs"/f"{number:03}.log"
    print(number, rule, task, *names, hint, flush=True)
    status = "exception"
    try:
        status = guard(cmd, log, record, flags)
    finally:
        record.update(status=status)
        (log.with_suffix(".json")).write_text(json.dumps(record, sort_keys=True)+"\n")
    print(status, record.get("wall_s"), record.get("peak_rss_bytes"), flush=True)
    if status == "complete":
        for name in names:
            folder = name+"-"+rule
            (staging/folder).rename(out/"paths"/folder)
        staging.rmdir()
    return status


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--scope", choices=["small","seed17","full","tests"], required=True)
    args = parser.parse_args()
    for k,v in dict(JULIA_LOAD_PATH="@:@stdlib", JULIA_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1").items():
        if os.environ.get(k) != v:
            raise ValueError(f"Set {k}={v}")
    out = args.output.resolve()
    if out.is_relative_to(ROOT):
        raise ValueError("Choose a fresh output directory outside the checkout")
    out.mkdir()
    (out/"jobs").mkdir()
    (out/"paths").mkdir()
    with tempfile.TemporaryDirectory(dir=out) as tmp, (out/"scope").open("x") as lock:
        lock.write(args.scope+"\n")
        lock.flush()
        exp = Path(tmp)/"experimental"
        hashes = copy_variant(exp)
        (out/"source.json").write_text(json.dumps(hashes, sort_keys=True, indent=2)+"\n")
        sources = {"existing":(ROOT,hashes["existing"]), "experimental":(exp,hashes["experimental"])}
        number = 0

        def submit(rule, names):
            nonlocal number
            task = "study" if names else "tests"
            for hint in ("680M","530M"):
                number += 1
                status = launch(out, sources, task, rule, names, lock.fileno(), hint, number)
                if status == "complete":
                    return
                if status == "timeout":
                    break
                time.sleep(12)
            if len(names) >= 2:
                mid = len(names)//2
                submit(rule, names[:mid])
                submit(rule, names[mid:])
            else:
                raise RuntimeError(f"Resource stop {status} {rule} {names}")

        if args.scope == "tests":
            for rule in sources:
                submit(rule, [])
        else:
            for names in jobs(args.scope):
                for rule in sources:
                    submit(rule, names)
    if args.scope != "tests":
        from compare import collect
        collect(out)


if __name__ == "__main__":
    main()
