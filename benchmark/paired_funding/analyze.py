"""Recompute the paired IIb summaries from the compact evidence using Python 3.11+."""
import argparse
import csv
from collections import defaultdict
from fractions import Fraction
from itertools import product
import math
from pathlib import Path
import random

if __package__:
    from .design import ARMS, BLOCKS, BUDGET, SPEC
else:
    from design import ARMS, BLOCKS, BUDGET, SPEC

PRIMARY = ("F_per_S", "X_per_S", "financial_per_Q")
REFERENCE = SPEC["reference"]
METHODS = SPEC["methods"]
ORIGINS = ("source", "follower")
GROUPS = ("4-5", "6-9", "10-19", "20+")
WINDOWS = range(1, 5)
LOW = [f"t_low_{asset}{k}" for k in (1, 5) for asset in ("cash", "shares", "either")]
N = SPEC["agents"]
HORIZON = SPEC["horizon"]


def ratio(a, b):
    return Fraction(a, b) if b else None


def minus(a, b):
    return None if a is None or b is None else a - b


def mean(data):
    return math.fsum(data) / len(data) if data else None


def quantile(ordered, p):
    h = (len(ordered) - 1) * p
    j = int(h)
    a = ordered[j]
    return a if h == j else a + (ordered[j+1] - a) * (h - j)


def resamples(n):
    # Draw once, then apply the same seed ranks to every primary contrast.
    rng = random.Random(SPEC["analysis"]["seed"])
    return [bytes(rng.randrange(n) for _ in range(n)) for _ in range(SPEC["analysis"]["resamples"])]


def paired(values, draws=None):
    """Signed differences in predeclared seed order. None marks an undefined pair."""
    exact = [x for x in values if x is not None]
    xs = sorted(map(float, exact))
    n = len(xs)
    avg = mean(xs)
    pos = sum(x > 0 for x in exact)
    neg = sum(x < 0 for x in exact)
    constant = bool(n and min(exact) == max(exact))
    se = None
    if n > 1:
        se = 0.0 if constant else math.sqrt(math.fsum((x-avg)**2 for x in xs) / (n*(n-1)))
    q1, med, q3 = [quantile(xs, p) if n else None for p in (0.25, 0.5, 0.75)]
    lo = hi = valid_boot = None
    if draws is not None:
        data = [float(x) if x is not None else None for x in values]
        if n == len(data):
            boots = [math.fsum(map(data.__getitem__, block)) / n for block in draws]
        else:
            # Drop missing pairs within resample. Ranks still refer to the full design.
            boots = [avg_b for block in draws
                     if (avg_b := mean([data[i] for i in block if data[i] is not None])) is not None]
        valid_boot = len(boots)
        if boots:
            boots.sort()
            lo, hi = quantile(boots, .025), quantile(boots, .975)
    return dict(n=len(values), valid=n, mean=avg, mcse=se, median=med, q1=q1, q3=q3,
                iqr=minus(q3, q1), positive=pos, zero=n-pos-neg, negative=neg,
                sparse=int(n < 10 or pos+neg < 10), constant=int(constant),
                valid_boot=valid_boot, lo95=lo, hi95=hi)


def read(path, *key):
    """Index the compact CSVs without deriving ordering from physical execution."""
    index = {}
    with path.open(encoding="utf-8", newline="") as stream:
        for row in csv.DictReader(stream):
            for name, value in row.items():
                if value == "":
                    row[name] = None
                elif name != "run_id" and not name.endswith("_hash") and value.isdecimal():
                    row[name] = int(value)
            k = tuple(row[name] for name in key)
            if k in index:
                raise ValueError(f"{path.name} duplicate {k}")
            index[k] = row
    return index


def write(folder, name, rows, columns=None):
    def render(x):
        return format(float(x), ".12g") if isinstance(x, (float, Fraction)) else x

    with (folder / (name+".csv")).open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=columns or list(rows[0]), lineterminator="\n")
        writer.writeheader()
        for row in rows:
            writer.writerow({k: render(v) for k, v in row.items()})


def rates(row):
    return dict(F_per_S=ratio(row["followers"], row["sources"]),
                X_per_S=ratio(row["X"], row["sources"]),
                financial_per_Q=ratio(row["U"]-row["A"], row["Q"]),
                depth_per_Q=ratio(row["Q"]-row["U"], row["Q"]))


def outcomes(r, origins):
    vals = dict(**rates(r), coverage=ratio(r["two_sided"], r["slots"]), X=r["X"])
    for o in ORIGINS:
        origin = origins[r["run_id"], o]
        vals[o+"_X"] = origin["X"]
        vals[o+"_attempts"] = origin["attempts"]
        vals[o+"_X_per_attempt"] = ratio(origin["X"], origin["attempts"])
    if (vals["source_X"] + vals["follower_X"] != vals["X"] or
            vals["source_attempts"] != r["sources"] or vals["follower_attempts"] != r["followers"]):
        raise ValueError("Origin decomposition mismatch")
    return vals


def contrasts(c, n, gc, gn):
    dc, dn = minus(c, gc), minus(n, gn)
    own, own_ref = minus(n, c), minus(gn, gc)
    interaction = minus(dn, dc)
    if interaction != minus(own, own_ref):
        raise ValueError("Ownership identity mismatch")
    return dict(D_common=dc, D_natural=dn, O=own, interaction=interaction)


def compare(tables, estimates, volume, regime, seeds, draws):
    vectors = defaultdict(list)
    for s in seeds:
        c, n = [estimates[s, volume, regime, m] for m in METHODS]
        gc, gn = [estimates[s, volume, REFERENCE, m] for m in METHODS]
        changes = {}
        for y in c:
            deltas = contrasts(c[y], n[y], gc[y], gn[y])
            if volume != 100:
                # Match on seed, including for the V=100 reference difference.
                base = estimates[s, 100, regime, "common"][y]
                ref = estimates[s, 100, REFERENCE, "common"][y]
                deltas.update(V_common=minus(c[y], base),
                              V_natural=minus(n[y], estimates[s, 100, regime, "natural"][y]),
                              V_D_common=minus(deltas["D_common"], minus(base, ref)))
            for key, d in deltas.items():
                if regime == REFERENCE and key not in ("O", "V_common", "V_natural"):
                    continue
                vectors[key, y].append(d)
            changes[y] = deltas
        for key, d in changes["X"].items():
            if d != changes["source_X"][key] + changes["follower_X"][key]:
                raise ValueError("Traded-unit difference mismatch")
    for (comparison, y), values in vectors.items():
        primary = volume == 100 and comparison == "D_common" and y in PRIMARY
        tables["pairs"].append(dict(volume=volume, regime=regime, comparison=comparison,
                                    outcome=y, policy=int(BUDGET[regime] is None),
                                    **paired(values, draws if primary else None)))
    if regime != REFERENCE:
        for method in METHODS:
            x = vectors["D_"+method, "X"]
            f = vectors["D_"+method, "follower_attempts"]
            tables["signs"].append(dict(volume=volume, regime=regime, method=method, n=len(x),
                                        lower_X=sum(d < 0 for d in x), fewer_F=sum(d < 0 for d in f),
                                        both=sum(a < 0 and b < 0 for a, b in zip(x, f, strict=True))))


CHANGED = ["seed", "volume", "regime", "changed_bids", "changed_asks", "mid_changed",
           "O_F_per_S", "O_X_per_S", "O_financial_per_Q", "O_X", "O_F"]


def ownership(tables, manifest, runs, estimates, volume, regime, seeds):
    changes = []
    for s in seeds:
        common, natural = [(s, volume, regime, m) for m in METHODS]
        left, right = manifest[common]["run_id"], manifest[natural]["run_id"]
        bids, asks = [manifest[natural][k] for k in ("changed_bids", "changed_asks")]
        if not bids + asks:
            if left != right or estimates[common] != estimates[natural]:
                raise ValueError("Identical opening has differing results")
            continue
        if left == right:
            raise ValueError("Changed opening reused")
        mid = int(runs[left,]["mid_hash"] != runs[right,]["mid_hash"])
        diffs = [minus(estimates[natural][k], estimates[common][k])
                 for k in (*PRIMARY, "X", "follower_attempts")]
        changes.append(dict(zip(CHANGED, (s, volume, regime, bids, asks, mid, *diffs), strict=True)))
    tables["changed"].extend(changes)
    tables["ownership"].append(dict(volume=volume, regime=regime, n=len(seeds), changed=len(changes),
                                    mid_changed=sum(x["mid_changed"] for x in changes),
                                    changed_bids=sum(x["changed_bids"] for x in changes),
                                    changed_asks=sum(x["changed_asks"] for x in changes),
                                    sparse=int(len(changes) < 10)))


def averages(rows):
    """Average each column over defined run-level values. No ratios of means."""
    return {key: mean([r[key] for r in rows if r[key] is not None]) for key in rows[0]}


def activity(rows):
    result = averages([rates(r) for r in rows])
    return dict(n_S=sum(r["sources"] > 0 for r in rows), n_Q=sum(r["Q"] > 0 for r in rows),
                sum_S=sum(r["sources"] for r in rows), sum_F=sum(r["followers"] for r in rows),
                **{"sum_"+k: sum(r[k] for r in rows) for k in ("X", "Q", "U", "A")},
                **result)


def incidence(r):
    n = r["attempts"]
    eligible = n-r["no_depth"]
    return dict(eligible=eligible, per_attempt=ratio(r["financial"], n),
                per_eligible=ratio(r["financial"], eligible))


def exposures(rows, fields):
    stats = averages([dict({k: r[k] for k in fields}, **incidence(r)) for r in rows])
    return dict(n_attempts=sum(r["attempts"] > 0 for r in rows),
                n_eligible=sum(r["attempts"] > r["no_depth"] for r in rows), **stats)


def degree(rows, totals):
    fields = ("owners", "active", "ever", "attempts", "financial", "financial_suppressed",
              "suppressed", "sends")
    shares = []
    for r, total in zip(rows, totals, strict=True):
        owners = r["owners"]
        a = ratio(r["attempts"], total["attempts"])
        f = ratio(r["financial"], total["financial"])
        shares.append(dict(participation=ratio(r["active"], owners), bound_share=ratio(r["ever"], owners),
                           per_owner=ratio(r["attempts"], owners), attempt_share=a, financial_share=f,
                           excess=minus(f, a), **low_rates(r, owners, ("t_low_either1", "t_low_either5"))))
    gaps = [r["excess"] for r in shares if r["excess"] is not None]
    return dict(**exposures(rows, fields), **averages(shares),
                n_attempt_share=sum(t["attempts"] > 0 for t in totals),
                n_financial_share=len(gaps), undefined=len(rows)-len(gaps),
                above=sum(g > 0 for g in gaps), equal=sum(g == 0 for g in gaps),
                below=sum(g < 0 for g in gaps))


def low_rates(r, owners, fields):
    return {k[2:]: ratio(r[k], owners * HORIZON) if r[k] is not None else None for k in fields}


def market(rows):
    stats = []
    for r in rows:
        t = r["slots"]
        stats.append(dict(coverage=ratio(r["two_sided"], t), longest_gap=r["longest_gap"],
                          spread_cents=ratio(r["spread_cents_sum"], r["two_sided"]),
                          **{k: ratio(r[k+"_sum"], t) for k in
                             ("best_bid_depth", "best_ask_depth", "bid_depth", "ask_depth")},
                          **{k: ratio(r[k], t) for k in ("empty", "bid_only", "ask_only")},
                          **{k: r[k] for k in ("X", "ever", "repeat", "first_bind")},
                          **low_rates(r, N, LOW)))
    return dict(n_spread=sum(r["two_sided"] > 0 for r in rows),
                n_gap=sum(r["longest_gap"] > 0 for r in rows),
                max_gap=max(r["longest_gap"] for r in rows),
                n_first_bind=sum(r["first_bind"] is not None for r in rows), **averages(stats))


def resource(r):
    cash = r["free_cash"] + r["reserved_cash"]
    shares = r["free_shares"] + r["reserved_shares"]
    return dict(free_cash=r["free_cash"], reserved_cash=r["reserved_cash"], total_cash=cash,
                reserved_cash_fraction=ratio(r["reserved_cash"], cash),
                free_shares=r["free_shares"], reserved_shares=r["reserved_shares"], total_shares=shares,
                reserved_share_fraction=ratio(r["reserved_shares"], shares),
                wealth_sd_cents=math.sqrt(r["wealth_ss"]/N))


def summarize(tables, data, ctx, rows):
    ids = [r["run_id"] for r in rows]
    totals = ("attempts", "financial", "financial_suppressed", "cash_units", "inventory_units")
    flow = (*totals, "Q", "U", "A", "X", "L", "E", "full", "reduced", "suppressed", "none",
            "depth_only", "cash_only", "inventory_only", "mixed", "depth_units", "positive",
            "self_fills", "missed", "sends", "zero_sends_limit", "zero_sends_market")
    tables["levels"].append(dict(ctx, **activity(rows), binding=sum(r["financial"] > 0 for r in rows),
                                 sum_financial=sum(r["financial"] for r in rows),
                                 **exposures(rows, totals)))
    tables["market"].append(dict(ctx, **market(rows)))
    for w in WINDOWS:
        group = [data["windows"][i, w] for i in ids]
        tables["windows"].append(dict(ctx, window=w, **activity(group),
                                      coverage=mean([r["two_sided"]/18000 for r in group])))
    if BUDGET[ctx["regime"]] is not None:
        for w in range(5):
            group = [resource(data["resources"][i, w]) for i in ids]
            tables["resources"].append(dict(ctx, window=w, **averages(group)))
    for origin in (*ORIGINS, "all"):
        base = rows
        if origin != "all":
            base = [data["origins"][i, origin] for i in ids]
            tables["origins"].append(dict(ctx, origin=origin, **exposures(base, flow)))
            for kind, side in product(("limit", "market"), ("buy", "sell")):
                group = [data["cells"][i, origin, kind, side] for i in ids]
                counts = (*totals, "depth", "depth_units", "mixed")
                tables["cells"].append(dict(ctx, origin=origin, kind=kind, side=side,
                                            **exposures(group, counts)))
        for g in GROUPS:
            group = [data["degree"][i, origin, g] for i in ids]
            tables["degree"].append(dict(ctx, origin=origin, group=g, **degree(group, base)))


def build(compact_dir: Path, output_dir: Path):
    if compact_dir.resolve() == output_dir.resolve():
        raise ValueError("Keep the per-run evidence and summaries in separate directories")
    manifest = read(compact_dir/"manifest.csv", "seed", "volume", "regime", "method")
    expected = {(s, v, a, m) for s, v in BLOCKS for a in ARMS for m in METHODS}
    if set(manifest) != expected:
        raise ValueError("Logical key coverage")
    runs = read(compact_dir/"runs.csv", "run_id")
    if set(runs) != {(r["run_id"],) for r in manifest.values()}:
        raise ValueError("Physical key coverage")
    dims = {"origins": ("origin",), "cells": ("origin", "kind", "side"),
            "degree": ("origin", "group"), "windows": ("window",), "resources": ("window",)}
    data = {k: read(compact_dir/(k+".csv"), "run_id", *fields) for k, fields in dims.items()}
    logical = {k: runs[r["run_id"],] for k, r in manifest.items()}
    estimates = {k: outcomes(r, data["origins"]) for k, r in logical.items()}
    tables = defaultdict(list)
    draws = resamples(sum(v == 100 for _, v in BLOCKS))
    for volume in SPEC["volumes"]:
        seeds = [s for s, v in BLOCKS if v == volume]
        for regime in ARMS:
            compare(tables, estimates, volume, regime, seeds, draws)
            ownership(tables, manifest, runs, estimates, volume, regime, seeds)
            for method in METHODS:
                ctx = dict(volume=volume, regime=regime, method=method, n=len(seeds))
                summarize(tables, data, ctx, [logical[s, volume, regime, method] for s in seeds])
    output_dir.mkdir(parents=True, exist_ok=True)
    for name, rows in tables.items():
        write(output_dir, name, rows, CHANGED if name == "changed" else None)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compact_dir", type=Path)
    parser.add_argument("output_dir", type=Path)
    args = parser.parse_args()
    build(args.compact_dir, args.output_dir)
