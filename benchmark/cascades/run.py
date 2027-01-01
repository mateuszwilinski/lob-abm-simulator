"""Run one guarded Julia worker at a time. Never reuse a previous store."""
import json
from pathlib import Path
import sys
import tomllib

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from asymmetric_funding.run import guard
from opening_study.run import ROOT

DESIGN = tomllib.loads((HERE/"design.toml").read_text())


def batch(root, seeds, shares):
    root.mkdir()
    with (root/"worker.lock").open("x") as lock:
        for seed in seeds:
            for b in shares:
                name = f"s{seed}-b{b}"
                case = root/name
                case.mkdir()
                for mode in ("ordinary", "trace"):
                    print(name, mode, flush=True)
                    cmd = ["julia", "--project=.", "--startup-file=no", "--threads=1",
                           "--heap-size-hint=680M", str((HERE/"study.jl").relative_to(ROOT)),
                           str(case/mode), str(seed), str(b), mode]
                    job = dict(timeout_s=90, status="interrupted")
                    try:
                        job["status"] = guard(cmd, case/(mode+".log"), job, lock.fileno())
                    finally:
                        (case/(mode+".json")).write_text(json.dumps(job, indent=2)+"\n")
                    if job["status"] != "complete":
                        raise RuntimeError(name, mode, job)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[2] not in ("seed17", "all"):
        sys.exit("run.py NEW_DIRECTORY seed17|all")
    batch(Path(sys.argv[1]).resolve(),
          DESIGN["seeds"] if sys.argv[2]=="all" else DESIGN["seeds"][:1], DESIGN["shares"])
