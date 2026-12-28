"""Recompute the resource tables for the matched D pilot. Python 3.11+."""
import argparse
import csv
import io
import json
import math
from pathlib import Path
from statistics import median, quantiles
import tomllib

ARMS = ("unrestricted", "generous", "five", "extreme")
MODES = ("ordinary", "audit")
PHASES = ("setup", "prepare", "trading", "verify", "export")
METRICS = ("seconds", "bytes", "allocations", "gc_s", "compile_s")


def require(ok, *detail):
    if not ok:
        raise ValueError(*detail)


def records(path):
    with path.open(newline="") as f:
        return list(csv.DictReader(f))


def metadata(folder):
    with (folder / "run_meta.toml").open("rb") as f:
        return tomllib.load(f)


def ratio(num, den):
    return num / den if den else None


def jobs(root):
    """Report each Julia process once, even when it handled several paths."""
    rows, index = [], {}
    for path in sorted((root / "receipts").glob("*.json")):
        data = json.loads(path.read_bytes())
        if data.get("status") != "complete":
            continue
        items = data["items"]
        require(isinstance(items, list) and all(isinstance(s, str) for s in items),
                "job items", path)
        row = dict(job=path.name, n=len(items), items="|".join(items),
                   wall_s=data["wall_s"], peak_rss_bytes=data["peak_rss_bytes"],
                   swapout_bytes=data.get("swapout_bytes"), max_pressure=data.get("max_pressure"))
        require(row["peak_rss_bytes"] > 0 and math.isfinite(row["wall_s"])
                and row["wall_s"] > 0, "job resources", path)
        rows.append(row)
        for key in items:
            if key.startswith(("runs/", "perf/")):
                require(key not in index, "duplicate receipt", key)
                index[key] = row
    return rows, index


def evidence(root, index):
    refs = {}
    manifest = records(root / "manifest/manifest.csv")
    for item in manifest:
        run = item["run_id"]
        require(refs.setdefault(run, item["identity"]) == item["identity"], "run identity", run)
    require(len(manifest) == 56 and len(refs) == 40, "pilot coverage")
    rows = []
    for run, identity in sorted(refs.items()):
        key = f"runs/{run}"
        job = index[key]
        folder = root / key
        meta = metadata(folder)
        require(meta["identity"] == identity and meta["attempts"] > 0, "primary run", key)
        size = sum(path.stat().st_size for path in folder.iterdir() if path.is_file())
        rows.append(dict(run_id=run, job=job["job"], attempts=meta["attempts"],
                         processed=meta["processed"], evidence_bytes=size,
                         bytes_per_attempt=size / meta["attempts"],
                         temporary_csv_bytes=meta["mid_bytes"] + meta["event_bytes"],
                         job_peak_rss_bytes=job["peak_rss_bytes"]))
    return rows


def timed(folder):
    raw = records(folder / "timing.csv")
    first = raw[0]["mode"]
    require(first in MODES, "timing mode", folder)
    order = MODES if first == "ordinary" else MODES[::-1]
    expected = [(m, p) for m in order for p in ((*PHASES, "tables") if m == "audit" else PHASES)]
    require([(r["mode"], r["phase"]) for r in raw] == expected, "phase coverage", folder)
    values = {}
    for r in raw:
        x = {k: (int if k in ("bytes", "allocations") else float)(r[k]) for k in METRICS}
        require(all(math.isfinite(v) and v >= 0 for v in x.values()), "invalid timing", folder)
        values[r["mode"], r["phase"]] = x
    for m in MODES:
        parts = [r for (mode, phase), r in values.items() if mode == m]
        values[m, "total"] = {k: sum(r[k] for r in parts) for k in METRICS}
        require(values[m, "trading"]["seconds"] > 0, "empty trading timer", folder)
    return first, values


def measured(root, index, arm, samples, summaries, pairs):
    run = f"17-100-{arm}-common"
    control = metadata(root / "runs" / run)
    n = control["attempts"]
    batch, orders, peaks = [], [], []
    for trial in ("warm", "1", "2", "3"):
        key = f"perf/{run}/{trial}"
        job = index[key]
        folder = root / key
        require(metadata(folder) == control, "timed trajectory changed", key)
        first, values = timed(folder)
        for (m, p), x in values.items():
            samples.append(dict(run_id=run, trial=trial, first=first, job=job["job"], mode=m,
                                phase=p, attempts=n, **x, ns_per_attempt=1e9*x["seconds"]/n,
                                bytes_per_attempt=x["bytes"]/n))
        peaks.append(job["peak_rss_bytes"])
        if trial != "warm":
            batch.append(values)
            orders.append(first)
    require(orders[0] == orders[2] != orders[1], "execution order did not alternate", run)
    for m, p in batch[0]:
        x = {k: median(v[m, p][k] for v in batch) for k in METRICS}
        q1, _, q3 = quantiles([v[m, p]["seconds"] for v in batch], method="inclusive")
        summaries.append(dict(regime=arm, mode=m, phase=p, reps=len(batch), attempts=n, **x,
                              q1_s=q1, q3_s=q3, ns_per_attempt=1e9*x["seconds"]/n,
                              bytes_per_attempt=x["bytes"]/n, job_peak_rss_bytes=max(peaks)))
    for p in (*PHASES, "total"):
        ordinary, audit = ([v[m, p]["seconds"] for v in batch] for m in MODES)
        deltas = [a-b for b, a in zip(ordinary, audit)]
        ratios = [a/b for b, a in zip(ordinary, audit) if b]
        pairs.append(dict(regime=arm, phase=p, reps=len(batch), attempts=n,
                          ordinary_s=median(ordinary), audit_s=median(audit),
                          ratio_of_medians=ratio(median(audit), median(ordinary)),
                          median_paired_ratio=median(ratios) if len(ratios)==len(batch) else None,
                          median_paired_delta_s=median(deltas),
                          median_extra_ns_per_attempt=1e9*median(deltas)/n,
                          median_extra_bytes_per_attempt=median(v["audit",p]["bytes"] -
                                  v["ordinary",p]["bytes"] for v in batch)/n))
    return dict(seconds=median(sum(x[m,"total"]["seconds"] for m in MODES) for x in batch),
                rss=max(peaks))


def projection(cost, evidence_rows):
    sizes = {r["run_id"]: r["evidence_bytes"] for r in evidence_rows}
    comparisons = [(a, None) for a in ARMS]
    comparisons += [(a, "unrestricted") for a in ARMS[1:]]
    comparisons += [(a, "generous") for a in ARMS[2:]]
    for arm, other in comparisons:
        members = [arm, other] if other else [arm]
        n = len(members)
        yield dict(regime=arm, comparator=other, policy_pairs=100 if other else None,
                   paths=100*n, simulations=200*n,
                   seconds=100*sum(cost[a]["seconds"] for a in members),
                   evidence_bytes=100*sum(sizes[f"17-100-{a}-common"] for a in members),
                   peak_rss_proxy_bytes=max(cost[a]["rss"] for a in members))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--write", action="store_true", help="generate tables instead of verifying")
    args = parser.parse_args()
    root = args.out
    tables = {}
    tables["jobs"], index = jobs(root)
    tables["evidence"] = evidence(root, index)
    samples, summaries, pairs = [], [], []
    cost = {a: measured(root, index, a, samples, summaries, pairs) for a in ARMS}
    tables.update(samples=samples, medians=summaries, pairs=pairs,
                  projection=list(projection(cost, tables["evidence"])))
    folder = root / "performance"
    if args.write:
        folder.mkdir(exist_ok=True)
    for name, rows in tables.items():
        dest = folder / (name + ".csv")
        buf = io.StringIO()
        writer = csv.DictWriter(buf, rows[0], lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
        data = buf.getvalue().encode()
        if args.write:
            dest.write_bytes(data)
        else:
            require(dest.read_bytes() == data, "performance mismatch", name)
    print("Performance tables", "written" if args.write else "verified",
          "for 40 primary runs and 12 warmed pairs.")


if __name__ == "__main__":
    main()
