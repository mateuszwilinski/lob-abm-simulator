"""Offline checks for III compact evidence, reference controls and summary calculations."""
import argparse
from collections import Counter, defaultdict
import csv
from fractions import Fraction
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import tomllib

if __package__:
    from . import analyze as a
else:
    import analyze as a

FP = ("stop live book_hash owner_hash account_hash pending processed tie_hash queue_hash last_id "
      "highest events submissions fills X event_hash mid_hash snapshot_hash").split()
AUDIT = ("model input trace peak cutoff enqueued funded_claims unrestricted_updates cross_cash "
         "cross_shares cross_fills owner_checks").split()
CHART = "run block group sides missing buy flip n Q A X submitted suppressed zero_fill".split()
CONSTRAINT = "run block group buy market suppressed covered n".split()
QUOTES = ("two_sided", "bid_only", "ask_only", "empty")
MISSING = ("present", "lag_only", "current_only", "both")
LARGE = a.PLAN["large"]
ENDS = [LARGE["prefix"], *(t-1 for t in LARGE["steps"]), LARGE["slots"]]
BLOCKS = dict(full=(1, 2, 3, 4, 5), prefix=(1,), r1=(1, 2), r2=(3,), r3=(4,), r4=(5,))
SMALL_ANCHOR = dict(attempts=10442, full=8008, reduced=717, suppressed=1717, fills=4999,
                    X=8527, claims=2626, notifications=2373, missing_mid_limits=608, chart_limits=1548)
F_ANCHOR = dict(processed=395807, submissions=253797, fills=207643, X=582868, live=98,
                last_id=253898, pending=4824,
                mid_hash="f8f02889cf2648b9c40eb8d32d39faaabfd2841af33de4288cc1f40cfae46d54")


def require(ok, *message):
    if not ok:
        raise ValueError(*message)


def read(path, fields):
    with path.open(newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f, strict=True)
        names = reader.fieldnames or []
        require(len(names) == len(set(names)) and set(names) >= set(fields), "CSV columns", path)
        for i, row in enumerate(reader, 2):
            require(None not in row and None not in row.values(), "CSV width", path, i)
            yield row


def uint(r, k):
    require(re.fullmatch(r"0|[1-9][0-9]*", r[k]), "Unsigned integer", k, r[k])
    return int(r[k])


def flag(r, k):
    require(r[k] in ("0", "1"), "Boolean", k, r[k])
    return int(r[k])


def controls(root, runs, groups):
    pristine, = read(root/"pristine.csv", FP)
    require(all(pristine[k] == str(v) for k, v in F_ANCHOR.items()), "Pristine anchor")
    paths = {}
    for key, row in runs.items():
        run = "-".join(map(str, key[:-1]))
        require(row["run"] == run, "Run label", key)
        if key[-1] == "full":
            paths[run] = key
    limits = {}
    for fp in read(root/"fingerprints.csv", ["run", *FP, *AUDIT]):
        run = fp["run"]
        require(run in paths and run not in limits, "Fingerprint coverage", run)
        key = paths[run]
        large = key[0] == "F"
        for k in [*FP, *AUDIT]:
            if k.endswith("_hash") or k in ("model", "input", "trace"):
                require(re.fullmatch("[0-9a-f]{64}", fp[k]), "Fingerprint", run, k)
            elif k not in ("cross_cash", "cross_shares"):
                uint(fp, k)
        stop = limits[run] = int(fp["stop"])
        ends = ENDS if large else [a.PLAN["small"]["slots"]]
        require(0 < stop <= ends[-1], "Prefix stop", run)
        require(int(fp["peak"]) >= int(fp["pending"]) and
                int(fp["enqueued"]) == int(fp["pending"]) + int(fp["processed"]) and
                (int(fp["cutoff"]) > stop or int(fp["cutoff"]) == int(fp["pending"]) == 0) and
                int(fp["cross_fills"]) <= int(fp["fills"]) ==
                int(fp["funded_claims"]) + int(fp["unrestricted_updates"]), "Terminal counters", run)
        cash = Fraction(fp["cross_cash"].replace("//", "/"))
        shares = int(fp["cross_shares"])
        if key[2] != "mixed" or int(fp["cross_fills"]) == 0:
            require(cash == shares == int(fp["cross_fills"]) == 0, "Cross-policy flow", run)
        for period, blocks in (BLOCKS if large else {"full": (1,)}).items():
            record = runs[*key[:-1], period]
            complete = ends[blocks[-1]-1] <= stop
            require(complete == (record["status"] == "complete"), "Stop coverage", run, period)
            require(uint(record, "stop_slot") == stop, "Prefix horizon", run)
            if not complete:
                require(all(not record[k] for k in a.MARKET), "Partial outcome", run, period)
        if key[:-1] == ("F", 17, "unrestricted", "existing"):
            require(all(fp[k] == pristine[k] for k in FP), "Pristine replay mismatch")
            require(a.metrics(groups[key].values())["chart_limits"] == 10473 and
                    sum(g["missing_mid_limits"] for g in groups[key].values()) == 12,
                    "Chartist F control")
        if stop < ends[-1]:
            continue
        totals = a.metrics(groups[key].values())
        volume = 100 if large else next(d["volume"] for d in a.PLAN["small"]["designs"] if d["id"] == key[0])
        require(int(fp["processed"]) == totals["activations"] and
                int(fp["funded_claims"]) == totals["claims"] and
                int(fp["unrestricted_updates"]) == totals["notifications"] and
                int(fp["submissions"]) == totals["submitted"] and int(fp["fills"]) == totals["fills"] and
                int(fp["X"]) == totals["X"] and int(fp["last_id"]) == volume+1+totals["attempts"] and
                volume <= int(fp["highest"]) <= int(fp["last_id"]) and
                int(fp["events"]) == totals["submitted"] + totals["fills"] + totals["cancelled"],
                "Terminal totals", run)
    require(paths.keys() == limits.keys(), "Missing run fingerprint")
    small = [k for k in paths.values() if k[0] != "F" and k[3] == "existing"]
    require(len(small) == 12 and all(runs[k]["status"] == "complete" for k in small), "Small controls")
    totals = a.metrics([g for k in small for g in groups[k].values()])
    require(all(totals[k] == v for k, v in SMALL_ANCHOR.items()), "Small control totals", totals)
    return paths, limits


def sparse(root, paths, limits, profiles, policies, chart):
    """Check individual sparse cells before folding them into disjoint block counts."""
    fields = CHART if chart else CONSTRAINT
    file = "chart.csv" if chart else "constraints.csv"
    cells, seen = defaultdict(Counter), set()
    for r in read(root/file, fields):
        run, label, b = r["run"], r["group"], uint(r, "block")
        require(run in paths, "Unknown run", run)
        design, _, policy, rule, _ = paths[run]
        ends = ENDS if design == "F" else [a.PLAN["small"]["slots"]]
        require(label in profiles[design] and 1 <= b <= len(ends) and ends[b-1] <= limits[run],
                "Unknown group or incomplete block", run, label, b)
        identity = tuple(r[k] for k in fields[:fields.index("n")])
        n, buy = uint(r, "n"), flag(r, "buy")
        require(n > 0 and identity not in seen, "Empty or duplicate cell", identity)
        seen.add(identity)
        cell = cells[run, label, b]
        if chart:
            side, state, flip = r["sides"], r["missing"], flag(r, "flip")
            current_missing = state in ("current_only", "both")
            require(profiles[design][label][0] == "Chartist" and side in QUOTES and state in MISSING and
                    current_missing == (side != "two_sided") and
                    (buy == (rule == "experimental" and flip) if current_missing else not flip),
                    "Chartist direction", identity)
            q, admitted, x, submitted, suppressed, zero = [uint(r, k) for k in CHART[-6:]]
            require(submitted + suppressed == n <= q and zero <= submitted <= admitted <= q and
                    submitted-zero <= x <= admitted and bool(x) == (submitted > zero),
                    "Chartist units", identity)
            cell.update(limits=n, Q=q, A=admitted, X=x, submitted=submitted, suppressed=suppressed,
                        positive=submitted-zero, missing_mid_limits=n*current_missing,
                        both_missing=n*(state == "both"), missing_lag_only=n*(state == "lag_only"),
                        flips=n*flip)
        else:
            require(policies[design, policy][label] == "individual", "Unfunded constraint", identity)
            market, suppressed, covered = [flag(r, k) for k in ("market", "suppressed", "covered")]
            cell.update(financial=n, cash=n*buy, inventory=n*(1-buy), covered=n*covered,
                        financial_suppressed=n*suppressed, financial_reduced=n*(1-suppressed),
                        market=n*market, suppressed_limits=n*(1-market)*suppressed)
    return cells


def strategy(g, config, chart, constrained, key):
    """Check incoming proposals separately from activations, passive credits and renewals."""
    family = g["family"]
    attempted, limit, market = g["attempts"], g["limits"], g["markets"]
    active = g["activations"] - g["claims"] - g["notifications"]
    require(not g["notifications" if g["funding"] == "individual" else "claims"],
            "Passive funding", key)
    require(g["full"] + g["depth_only"] + g["financial"] == attempted and
            g["no_depth"] <= g["depth_only"] <= g["depth"] <= market and
            g["depth"] - g["depth_only"] <= g["cash"] and
            g["depth"] <= g["Q"]-g["U"] and g["financial"] <= g["U"]-g["A"] and
            bool(g["depth"]) == (g["Q"] > g["U"]) and
            (g["funding"] == "individual" or g["depth"] == 0) and
            g["submitted"] <= g["A"] and bool(g["submitted"]) == bool(g["A"]) and
            bool(g["positive"]) == bool(g["X"]), "Loss decomposition", key)
    for k in ("financial", "cash", "inventory", "covered", "financial_reduced", "financial_suppressed"):
        require(g[k] == constrained[k], "Constraint count", key, k)
    require(constrained["market"] <= market and
            g["financial"] - constrained["market"] <= limit, "Constraint kind", key)
    for k in ("missing_mid_limits", "missing_lag_only", "both_missing", "flips"):
        require(g[k] == chart[k], "Chartist count", key, k)
    if family == "Chartist":
        require(limit == chart["limits"] and chart["suppressed"] == constrained["suppressed_limits"] and
                chart["A"] == chart["X"] + g["L"] and
                0 <= g["X"]-chart["X"] <= g["A"]-chart["A"] <= g["U"]-chart["Q"] <= g["Q"]-chart["Q"] and
                0 <= g["positive"]-chart["positive"] <= g["submitted"]-chart["submitted"] <= market,
                "Chartist limit and market reconciliation", key)
    if family == "MarketMaker":
        require(active == g["ladders"] and attempted == limit == 2*(config["K"]+1)*active and
                g["Q"] == attempted*config["size"] and not g["E"], "Maker ladder", key)
    else:
        require(not g["ladders"], "Unexpected ladder", key)
    if family == "MarketTaker":
        require(active == g["parents"] + g["chunks"] and g["chunks"] == market == attempted and
                not g["L"], "Taker plans", key)
    else:
        require(not g["parents"] and not g["chunks"], "Unexpected parent or chunk", key)
    if family in ("Chartist", "Fundamentalist"):
        require(active == attempted + g["failed_signals"] + g["expiries"], "Signal decisions", key)
    else:
        require(not g["expiries"] and not g["failed_signals"], "Unexpected signal or expiry", key)
    if family == "NoiseTrader":
        require(active >= attempted + g["cancelled"], "Noise activations", key)


def reconcile(root, groups, paths, limits):
    profiles, policies = a.populations()
    charts, constraints = [sparse(root, paths, limits, profiles, policies, c) for c in (True, False)]
    configs = {}
    for kind in ("large", "small"):
        spec = tomllib.loads((a.HERE.parents[1]/a.PLAN[kind+"_template"]).read_text())
        configs[kind] = {g["label"]: g for g in spec["groups"]}
    for key, rows in groups.items():
        large = key[0] == "F"
        run = "-".join(map(str, key[:-1]))
        blocks = BLOCKS[key[-1]] if large else [1]
        for label, g in rows.items():
            totals = []
            for cells in (charts, constraints):
                total = Counter()
                for b in blocks:
                    total.update(cells.get((run, label, b), {}))
                totals.append(total)
            strategy(g, configs["large" if large else "small"][label], *totals, (run, key[-1], label))


def check(root: Path, summary: Path):
    # Check row shape and detect duplicate headers before the statistical reader indexes the grid.
    for name, fields in (("runs", [*a.KEY, "run", "status", "stop_slot", *a.MARKET]),
                         ("groups", ["run", "interval", "group", "family", "funding", *a.COUNTS])):
        for _ in read(root/(name+".csv"), fields):
            pass
    runs, groups, _, _ = a.intervals(root)
    require(len(runs) == 216 and len(a.SEEDS) == 8 and a.PLAN["planned"] == 56, "Unexpected grid")
    paths, limits = controls(root, runs, groups)
    reconcile(root, groups, paths, limits)
    with TemporaryDirectory() as work:
        dest = Path(work)
        a.build(root, dest)
        for name in ("levels.csv", "changes.csv", "summary.csv"):
            require((summary/name).read_bytes() == (dest/name).read_bytes(), "Summary mismatch", name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("summary", type=Path)
    args = parser.parse_args()
    check(args.root, args.summary)
    print("Verified III compact counts, reference controls and summaries.")
