"""Recompute the III strategy rates, within-seed changes and eight-seed summaries."""
import argparse
from collections import defaultdict
import csv
from fractions import Fraction
from hashlib import sha256
from itertools import product
from pathlib import Path
from statistics import median
import tomllib

HERE = Path(__file__).resolve().parent
PLAN = tomllib.loads((HERE/"design.toml").read_text())
SEEDS = PLAN["large"]["seeds"]
SMALL = [d["id"] for d in PLAN["small"]["designs"]]
POLICIES = PLAN["large"]["policies"]
RULES = PLAN["rules"]
REGIMES = ("r1", "r2", "r3", "r4")
STOPS = [0, *(x-1 for x in PLAN["large"]["steps"]), PLAN["large"]["slots"]]
DURATION = dict(full=STOPS[-1], prefix=PLAN["large"]["prefix"],
                **{r: STOPS[i+1]-STOPS[i] for i, r in enumerate(REGIMES)})
COUNTS = ("owners activations ladders parents chunks failed_signals attempts limits markets full "
          "reduced suppressed submitted positive Q U A X L E fills self_fills partial_fills "
          "financial financial_reduced financial_suppressed no_depth depth depth_only cash "
          "inventory covered claims notifications cancelled expiries missing_mid_limits "
          "missing_lag_only both_missing flips").split()
MARKET = ("slots", "two_sided", "bid_only", "ask_only", "empty")
KEY = ("design", "seed", "policy", "rule", "interval")


def ratio(a, b):
    return Fraction(a, b) if b else None


def require(ok, *message):
    if not ok:
        raise ValueError(*message)


def cases():
    for design in (*SMALL, "F"):
        grid = PLAN["large" if design == "F" else "small"]
        periods = ("full", "prefix", *REGIMES) if design == "F" else ("full",)
        yield from product([design], grid["seeds"], grid["policies"], RULES, periods)


def populations():
    """Keep the original group identities even if an entire interval is unavailable."""
    profiles, funding = {}, {}
    for kind in ("large", "small"):
        data = (HERE.parents[1]/PLAN[kind+"_template"]).read_bytes()
        require(sha256(data).hexdigest() == PLAN[kind+"_sha256"], "Template hash")
        groups = tomllib.loads(data.decode())["groups"]
        for design in (["F"] if kind == "large" else SMALL):
            profiles[design] = {g["label"]: (g["label"].split("(")[0], g["count"]) for g in groups}
            for policy in PLAN[kind]["policies"]:
                funding[design, policy] = {g["label"]: g["funding"] if policy == "mixed" else policy
                                           for g in groups}
    return profiles, funding


def check_group(g):
    n, f = g["attempts"], g["financial"]
    require(min(g[k] for k in COUNTS) >= 0 and g["owners"] > 0, "Invalid strategy count")
    require(n == g["limits"] + g["markets"] == g["submitted"] + g["suppressed"] and
            g["positive"] <= g["submitted"] == g["full"] + g["reduced"], "Admission counts")
    require(n <= g["Q"] and 0 <= g["X"] <= g["A"] <= g["U"] <= g["Q"] and
            g["A"] == g["X"] + g["L"] + g["E"] and
            max(g["positive"], g["self_fills"], g["partial_fills"]) <= g["fills"] <= g["X"],
            "Executed shares")
    require(g["covered"] <= f == g["cash"] + g["inventory"] ==
            g["financial_reduced"] + g["financial_suppressed"] <= n-g["no_depth"] and
            g["suppressed"] == g["no_depth"] + g["financial_suppressed"] and
            bool(f) == (g["U"] > g["A"]) and
            (g["funding"] == "individual" or f == 0), "Financial counts")
    chart = g["limits"] if g["family"] == "Chartist" else 0
    missing = g["missing_mid_limits"]
    require(max(g["both_missing"], g["flips"]) <= missing and
            missing + g["missing_lag_only"] <= chart, "Chartist denominator")


def intervals(root):
    """Index the prescribed grid independently of execution and input row order."""
    runs, lookup, identities = {}, {}, {}
    with (root/"runs.csv").open(newline="", encoding="utf-8") as stream:
        for r in csv.DictReader(stream):
            r["seed"] = int(r["seed"])
            key = tuple(r[k] for k in KEY)
            ref = r["run"], r["interval"]
            require(r["run"] and key not in runs and ref not in lookup and
                    identities.setdefault(r["run"], key[:-1]) == key[:-1], "Duplicate run or interval", key)
            require(r["status"] in ("complete", "price-stopped"), "Unknown status", key)
            if r["status"] == "complete":
                for k in MARKET:
                    r[k] = int(r[k])
                slots = DURATION[r["interval"]] if r["design"] == "F" else PLAN["small"]["slots"]
                require(r["slots"] == slots and min(r[k] for k in MARKET) >= 0 and
                        r["slots"] == sum(r[k] for k in MARKET[1:]), "Quote occupancy", key)
            runs[key] = r
            lookup[ref] = key
    require(runs.keys() == set(cases()) and len(identities) == PLAN["planned"], "Study coverage")
    groups = defaultdict(dict)
    templates, policies = populations()
    with (root/"groups.csv").open(newline="", encoding="utf-8") as stream:
        for g in csv.DictReader(stream):
            key = lookup.get((g["run"], g["interval"]))
            label, funding = g["group"], g["funding"]
            require(key in runs and runs[key]["status"] == "complete" and label and label not in groups[key],
                    "Unexpected, stopped or duplicate group", key, label)
            require(funding in POLICIES and (key[2] == "mixed" or funding == key[2]), "Funding", key, label)
            for k in COUNTS:
                g[k] = int(g[k])
            check_group(g)
            groups[key][label] = g
    for key, r in runs.items():
        if r["status"] != "complete":
            continue
        profile = {k: (g["family"], g["owners"]) for k, g in groups[key].items()}
        funds = {k: g["funding"] for k, g in groups[key].items()}
        require(templates[key[0]] == profile and policies[key[0], key[2]] == funds,
                "Strategy coverage", key)
        require(sum(g["fills"] - g["claims"] - g["notifications"] for g in groups[key].values()) == 0,
                "Aggressor and passive counts", key)
    for key, r in runs.items():
        if key[0] != "F" or key[-1] != "full":
            continue
        parts = [(*key[:-1], p) for p in REGIMES]
        complete = [runs[p]["status"] == "complete" for p in [(*key[:-1], "prefix"), *parts]]
        require(complete == sorted(complete, reverse=True) and complete[-1] == (r["status"] == "complete"),
                "Inconsistent stop across intervals")
        if not complete[-1]:
            continue
        for k in MARKET:
            require(r[k] == sum(runs[p][k] for p in parts), "Regime sum", key, k)
        for label, g in groups[key].items():
            for k in COUNTS[1:]:
                require(g[k] == sum(groups[p][label][k] for p in parts), "Strategy sum", key, label, k)
    return runs, groups, templates, policies


def metrics(rows, market=None):
    """Aggregate disjoint groups before dividing. Each aggressor contributes to exactly one group."""
    t = {k: sum(g[k] for g in rows) for k in COUNTS}
    n, f, q, a = t["attempts"], t["financial"], t["Q"], t["A"]
    t.update(eligible=n-t["no_depth"], zero_fill=t["submitted"]-t["positive"],
             financial_units=t["U"]-a, depth_units=q-t["U"],
             chart_limits=sum(g["limits"] for g in rows if g["family"] == "Chartist"),
             signal_tests=sum(g["markets"]+g["failed_signals"] for g in rows
                              if g["family"] in ("Chartist", "Fundamentalist")))
    t.update(attempts_per_owner=ratio(n, t["owners"]), X_per_attempt=ratio(t["X"], n),
             X_per_owner=ratio(t["X"], t["owners"]))
    for k in ("submitted", "reduced", "suppressed", "positive", "financial",
              "financial_reduced", "financial_suppressed", "no_depth", "depth", "cash", "inventory"):
        t[k+"_pct"] = ratio(100*t[k], n)
    t.update(financial_eligible_pct=ratio(100*f, t["eligible"]),
             covered_pct=ratio(100*t["covered"], f),
             financial_Q_pct=ratio(100*t["financial_units"], q),
             depth_Q_pct=ratio(100*t["depth_units"], q),
             zero_fill_pct=ratio(100*t["zero_fill"], t["submitted"]),
             failed_signal_pct=ratio(100*t["failed_signals"], t["signal_tests"]),
             self_fill_pct=ratio(100*t["self_fills"], t["fills"]),
             partial_fill_pct=ratio(100*t["partial_fills"], t["fills"]),
             X_A_pct=ratio(100*t["X"], a),
             missing_mid_pct=ratio(100*t["missing_mid_limits"], t["chart_limits"]),
             missing_lag_only_pct=ratio(100*t["missing_lag_only"], t["chart_limits"]),
             both_missing_pct=ratio(100*t["both_missing"], t["chart_limits"]),
             flips_pct=ratio(100*t["flips"], t["chart_limits"]),
             flips_trigger_pct=ratio(100*t["flips"], t["missing_mid_limits"]))
    if market is not None:
        t.update({k: market[k] for k in MARKET})
        t["coverage_pct"] = ratio(100*t["two_sided"], t["slots"])
    return t


def scopes(design, profile, funds):
    """Stable groups across policies, plus funding margins for mixed runs."""
    yield ("market", "", ""), list(profile)
    for family in sorted({v[0] for v in profile.values()}):
        labels = [k for k, v in profile.items() if v[0] == family]
        yield ("strategy", family, ""), labels
        if design != "F" and family == "Chartist":
            for k in labels:
                yield ("group", family, k), [k]
    if len(set(funds.values())) > 1:
        for funding in POLICIES:
            yield ("funding", "", funding), [k for k in profile if funds[k] == funding]


def profiles(root):
    runs, groups, templates, policies = intervals(root)
    panel = {}
    for key in cases():
        design, seed, policy, rule, period = key
        profile, funds = templates[design], policies[design, policy]
        r = runs[key]
        panel[key] = {}
        for scope, labels in scopes(design, profile, funds):
            modes = {funds[k] for k in labels}
            actual = next(iter(modes)) if len(modes) == 1 else policy
            data = {}
            if r["status"] == "complete":
                data = metrics([groups[key][k] for k in labels], r if scope[0] == "market" else None)
            panel[key][scope] = (r["run"], r["status"], actual, data)
    return panel


def comparisons(policy, rule, small):
    """The loop visits each left arm once, matching on every other design coordinate."""
    if rule == "experimental":
        yield "experimental-existing", policy, "existing"
    if policy == "individual":
        yield "individual-unrestricted", "unrestricted", rule
        if small:
            yield "individual-mixed", "mixed", rule
    if policy == "mixed":
        yield "mixed-unrestricted", "unrestricted", rule


def minus(left, right):
    return {k: v-right[k] if v is not None and right[k] is not None else None
            for k, v in left.items()} if left and right else {}


def statistics(values):
    xs = [x for x in values if x is not None]
    return dict(valid=len(xs), mean=ratio(sum(xs), len(xs)), median=median(xs) if xs else None,
                min=min(xs, default=None), max=max(xs, default=None),
                positive=sum(x > 0 for x in xs), zero=sum(x == 0 for x in xs),
                negative=sum(x < 0 for x in xs))


def summarize(panel):
    levels, changes, samples = [], [], defaultdict(list)
    for (design, seed, policy, rule, period), sections in panel.items():
        for key, (run, status, funding, values) in sections.items():
            scope, family, group = key
            context = dict(design=design, seed=seed, policy=policy, rule=rule, interval=period,
                           scope=scope, family=family, group=group if scope == "group" else "")
            levels.append(dict(context, run=run, funding=funding, status=status, **values))
            if design == "F":
                samples["level", policy, rule, period, scope, family, ""].append(values)
            for name, p, r in comparisons(policy, rule, design != "F"):
                ref = panel[design, seed, p, r, period]
                # A funding margin in a mixed market has no matching population
                # in a pure arm. The same owners still compare by strategy and group.
                if scope == "funding" and p != policy:
                    continue
                other, state, funds, baseline = ref[key]
                delta = minus(values, baseline)
                changes.append(dict(context, comparison=name, left_run=run, right_run=other,
                                    left_status=status, right_status=state,
                                    left_funding=funding, right_funding=funds, **delta))
                if design == "F":
                    samples["change", policy, rule, period, scope, family, name].append(delta)
    summary = []
    for (kind, policy, rule, interval, scope, family, name), data in samples.items():
        require(len(data) == len(SEEDS), "Paired rank coverage")
        ctx = dict(kind=kind, design="F", policy=policy, rule=rule, interval=interval, scope=scope,
                   family=family, comparison=name, planned=len(data), complete=sum(bool(v) for v in data))
        names = metrics([], dict.fromkeys(MARKET, 0) if scope == "market" else None)
        for k in names:
            summary.append(dict(ctx, measure=k, **statistics([v.get(k) for v in data])))
    return levels, changes, summary


def write(folder, name, rows):
    fields = list(dict.fromkeys(k for row in rows for k in row))
    with (folder/(name+".csv")).open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, lineterminator="\n")
        writer.writeheader()
        for row in rows:
            writer.writerow({k: format(float(v), ".12g") if isinstance(v, (float, Fraction)) else v
                             for k, v in row.items()})


def build(root: Path, dest: Path):
    tables = summarize(profiles(root))
    dest.mkdir(parents=True, exist_ok=True)
    for name, rows in zip(("levels", "changes", "summary"), tables, strict=True):
        write(dest, name, rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    build(args.root, args.dest)
