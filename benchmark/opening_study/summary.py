"""Recompute the opening study summaries. Run audit.py on the same input first."""
import argparse
import csv
import io
import itertools
import math
import tempfile
from collections import Counter, defaultdict
from pathlib import Path
from statistics import median

BUDGET = dict(unrestricted=None, generous=5000, mild=500, intermediate=100, strong=25, extreme=2)
METHODS = ("natural", "common")
VOLUMES = (0, 100, 1000)
AGENTS = 1000
SUCCESS = {"unchanged", "reassigned", "identical", "imposed"}


def ratio(n, d):
    return n / d if d else None


def stats(values):
    xs = sorted(x for x in values if x is not None)
    if not xs:
        return dict(n=0, mean=None, minimum=None, median=None, p95=None, maximum=None)
    n = len(xs)
    # ceil(0.95 n) equals n - floor(n/20).
    return dict(n=n, mean=math.fsum(xs)/n, minimum=xs[0], median=median(xs),
                p95=xs[n - n//20 - 1], maximum=xs[-1])


def summarize(keys, records):
    for metric in records[0]:
        yield dict(keys, metric=metric, **stats(row[metric] for row in records))


def read_batch(path):
    with path.open(newline="") as src:
        yield from csv.DictReader(src)


def measures(row):
    # All fields from corrected through changed_owners are scalar measurements.
    fields = list(row)
    data = {k: float(row[k]) if row[k] else None
            for k in fields[fields.index("corrected"):fields.index("actual")]}
    if row["status"] not in SUCCESS:
        return data
    volume = int(row["volume"])
    moved = data["moved_bids"] + data["moved_asks"]
    data.update(moved=moved, moved_fraction=ratio(moved, volume),
                moved_bid_fraction=ratio(data["moved_bids"], data["bids"]),
                moved_ask_fraction=ratio(data["moved_asks"], data["asks"]),
                committed_fraction=data["owners"]/AGENTS)
    for k in ("zero_cash", "zero_shares", "zero_either", "zero_both",
              "low_cash", "low_shares", "cross_cash", "cross_shares"):
        data[k+"_fraction"] = ratio(data[k], AGENTS) if data[k] is not None else None
    b = BUDGET[row["regime"]]
    data["free_cents"] = None if b is None else AGENTS*b*10000 - data["bid_cents"]
    data["free_shares"] = None if b is None else AGENTS*b - data["ask_units"]
    return data


def coverage(counts):
    if counts.keys() - SUCCESS - {"rejected", "unavailable"}:
        raise ValueError(f"Unknown setup outcome in {counts}")
    available = sum(counts.values()) - counts["unavailable"]
    accepted = available - counts["rejected"]
    changed = counts["reassigned"] + counts["imposed"]
    return dict(keys=sum(counts.values()), unavailable=counts["unavailable"], attempts=available,
                rejected=counts["rejected"], success=accepted,
                same_sample=counts["unchanged"] + counts["identical"],
                changed_sample=changed, changed_per_attempt=ratio(changed, available),
                changed_per_success=ratio(changed, accepted))


def summarize_arm(key, cases, outcomes):
    volume, regime, method = key
    group = dict(volume=volume, regime=regime, method=method, B=BUDGET[regime])
    totals = coverage(Counter(outcomes.values()))
    good = [row for seed, row in cases.items() if outcomes[seed] in SUCCESS]
    totals.update(empty=sum(not r["bids"] and not r["asks"] for r in good),
                  bid_only=sum(r["bids"] > 0 and not r["asks"] for r in good),
                  ask_only=sum(r["asks"] > 0 and not r["bids"] for r in good),
                  repaired=sum(r["corrected"] > 0 for r in good),
                  moved_and_repaired=sum(r["corrected"] > 0 and r["moved"] > 0 for r in good))
    for k in ("corrected", "bids", "asks", "moved_bids", "moved_asks", "moved"):
        totals[k] = int(sum(r[k] for r in good))
    thresholds = [r["B_min"] for r in cases.values() if r["B_min"] is not None]
    b = BUDGET[regime]
    valid = len(thresholds) if b is not None else 0
    below = sum(x <= b for x in thresholds) if valid else None
    totals.update(draws_for_threshold=valid, B_sufficient=below, B_sufficient_fraction=ratio(below, valid))
    moved = Counter(int(r["moved"]) for r in good)
    frequency = [dict(group, moved=n, count=count, success=len(good), fraction=count/len(good))
                 for n, count in sorted(moved.items())]
    summary = list(summarize(group, good)) if good else []
    return dict(group, **totals), summary, frequency


def sampled(volume, cases, outcomes):
    # Unrestricted natural ownership is the sampled assignment, even when a funded arm fails.
    reference = cases[volume, "unrestricted", "natural"]
    for regime in BUDGET:
        key = volume, regime, "natural"
        groups = defaultdict(list)
        for seed, source in reference.items():
            row = cases[key][seed]
            fields = {k: source[k] for k in (
                "imbalance", "owners", "max_orders", "max_bid_cents", "max_ask_units",
                "bid_hhi", "ask_hhi", "B_min")}
            fields["abs_imbalance"] = None if source["imbalance"] is None else abs(source["imbalance"])
            for k in ("short_cash", "short_shares", "short_both"):
                fields[k] = row[k]
            fields["short_either"] = None
            if fields["short_both"] is not None:
                fields["short_either"] = row["short_cash"] + row["short_shares"] - row["short_both"]
            groups[outcomes[key][seed]].append(fields)
        for status, rows in sorted(groups.items()):
            yield from summarize(dict(volume=volume, regime=regime, status=status,
                                      seeds=len(rows)), rows)


def minimum(volume, reference):
    for metric in ("min_cash_B", "min_shares_B", "B_min"):
        counts = Counter(r[metric] for r in reference.values() if r[metric] is not None)
        cumulative = 0
        for b, n in sorted(counts.items()):
            cumulative += n
            yield dict(volume=volume, metric=metric, B=int(b), count=n, cumulative=cumulative,
                       valid=sum(counts.values()), cdf=cumulative/sum(counts.values()))


def differences(left, right):
    changed, owners = 0, set()
    for order in left.keys() | right.keys():
        original = (left.get(order) or right[order])[0]
        a = left.get(order, (original, original))[1]
        b = right.get(order, (original, original))[1]
        if a != b:
            changed += 1
            owners.update((a, b))
    return changed, len(owners)


def paired(volume, cases, outcomes, moves):
    def contrasts():
        for r in BUDGET:
            yield (r, "natural"), (r, "common")
        for method in METHODS:
            for a, b in itertools.combinations(BUDGET, 2):
                yield (a, method), (b, method)
    fields = ("moved", "owners", "max_orders", "bid_hhi", "ask_hhi", "max_bid_cents",
              "max_ask_units", "bid_cents", "ask_units", "cash_fraction", "shares_fraction",
              "free_cents", "free_shares", "zero_cash", "zero_shares", "zero_either",
              "zero_both", "low_cash", "low_shares", "cross_cash", "cross_shares")
    for (a, m), (b, n) in contrasts():
        left, right = (volume, a, m), (volume, b, n)
        rows = []
        for seed, x in cases[left].items():
            if outcomes[left][seed] not in SUCCESS or outcomes[right][seed] not in SUCCESS:
                continue
            y = cases[right][seed]
            from_a = moves.get((seed, volume, a if m == "natural" else "extreme"), {})
            from_b = moves.get((seed, volume, b if n == "natural" else "extreme"), {})
            changed, owners = differences(from_a, from_b)
            if m != n and (x["changed_orders"], x["changed_owners"]) != (changed, owners):
                raise ValueError(f"Incorrect natural/common difference at {seed}, {left}")
            delta = {k: y[k]-x[k] if x[k] is not None and y[k] is not None else None for k in fields}
            rows.append(dict(different_orders=changed, different_owners=owners, **delta))
        keys = dict(volume=volume, regime_a=a, method_a=m, regime_b=b, method_b=n,
                    seeds=len(cases[left]), pairs=len(rows),
                    different_books=sum(r["different_orders"] > 0 for r in rows))
        if rows:
            yield from summarize(keys, rows)


def self_check():
    counts = coverage(Counter(["unchanged", "reassigned", "rejected"]))
    assert counts["changed_per_attempt"] == 1/3 and counts["changed_per_success"] == 1/2
    rejected = coverage(Counter(rejected=1))
    assert rejected["changed_per_attempt"] == 0 and rejected["changed_per_success"] is None
    blocked = coverage(Counter(unavailable=6))
    assert blocked["attempts"] == blocked["success"] == 0 and blocked["changed_per_attempt"] is None
    assert differences({1: (1, 2), 3: (3, 5)}, {1: (1, 4), 2: (5, 3)}) == (3, 4)
    with tempfile.TemporaryDirectory() as d:
        path = Path(d)/"pilot"/"batch"
        path.mkdir(parents=True)
        (path/"moves.csv").write_text("")
        for n, reason in [(1, "Incomplete"), (2, "Duplicate")]:
            (path/"cases.csv").write_text("seed,volume,regime,method,status,corrected,actual\n"
                                          + "17,100,extreme,natural,rejected,0,\n"*n)
            try:
                summarize_all(Path(d), True)
            except ValueError as exc:
                if not str(exc).startswith(reason):
                    raise
            else:
                raise RuntimeError(f"Undetected fixture error {reason}")
    print("Synthetic rejection, denominator and key tests passed.")


def summarize_all(root, pilot):
    seeds = set((17, 24, 30, 65) if pilot else range(1, 1001))
    keys = list(itertools.product(VOLUMES, BUDGET, METHODS))
    cases, outcomes = {k: {} for k in keys}, {k: {} for k in keys}
    moves, degree = defaultdict(dict), defaultdict(list)
    for path in sorted((root / ("pilot" if pilot else "full")).glob("*/cases.csv")):
        for r in read_batch(path):
            seed = int(r["seed"])
            key = int(r["volume"]), r["regime"], r["method"]
            if seed in cases[key]:
                raise ValueError(f"Duplicate observation {key}, seed {seed}")
            cases[key][seed] = measures(r)
            outcomes[key][seed] = r["status"]
        for r in read_batch(path.with_name("moves.csv")):
            vol, reg = int(r["volume"]), r["regime"]
            transfers = moves[int(r["seed"]), vol, reg]
            transfers[int(r["id"])] = (int(r["sampled"]), int(r["owner"]))
            a, b = int(r["degree_from"]), int(r["degree_to"])
            degree[vol, reg, r["side"]].append(dict(sampled=a, replacement=b, difference=b-a))
    tables = {name: [] for name in ("groups", "measures", "frequency", "strata", "minimum", "pairs", "degrees")}
    for key in keys:
        if cases[key].keys() != seeds:
            raise ValueError(f"Incomplete or unexpected seed set in {key}")
        counts, stats_rows, frequency = summarize_arm(key, cases[key], outcomes[key])
        tables["groups"].append(counts)
        tables["measures"].extend(stats_rows)
        tables["frequency"].extend(frequency)
    for volume in VOLUMES:
        tables["minimum"].extend(minimum(volume, cases[volume, "unrestricted", "natural"]))
        tables["strata"].extend(sampled(volume, cases, outcomes))
        tables["pairs"].extend(paired(volume, cases, outcomes, moves))
    for (vol, reg, side), rows in sorted(degree.items()):
        group = dict(volume=vol, regime=reg, side=side,
                     higher=sum(r["difference"] > 0 for r in rows),
                     lower=sum(r["difference"] < 0 for r in rows))
        tables["degrees"].extend(summarize(group, rows))
    return tables


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--pilot", action="store_true")
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Use Python with assertions enabled")
    self_check()
    target = args.root / ("pilot_summary" if args.pilot else "summary")
    if args.write:
        target.mkdir(exist_ok=True)
    for name, rows in summarize_all(args.root, args.pilot).items():
        text = io.StringIO()
        out = csv.DictWriter(text, fieldnames=rows[0].keys(), lineterminator="\n")
        out.writeheader()
        out.writerows(rows)
        path = target / (name + ".csv")
        data = text.getvalue().encode()
        if args.write:
            path.write_bytes(data)
        elif path.read_bytes() != data:
            raise ValueError(f"Summary differs from evidence in {path}")
        print(path.name, len(rows), "summary rows")


if __name__ == "__main__":
    main()
