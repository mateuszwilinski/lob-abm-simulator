"""Reproduce IIc arm profiles and paired statistics from the two compact time tables."""
import argparse
import csv
from fractions import Fraction
from itertools import product
import math
from pathlib import Path
import random

if __package__:
    from .design import ARMS, LONG, PERIOD, SEEDS, SPEC, STEPS
else:
    from design import ARMS, LONG, PERIOD, SEEDS, SPEC, STEPS


PLAN = SPEC["analysis"]
REFERENCE = tuple(PLAN["reference"])
G = REFERENCE[0]
N = SPEC["population"]
LONG_SEEDS = SEEDS[:SPEC["long_ranks"]]
LOSSES = ("price-stopped", "resource-blocked", "unresolved", "unattempted")
PRIMARY = ("F_per_S", "X_per_S", "financial_pp")
OUTCOMES = (*PRIMARY, "X", "source_X", "follower_X", "sources", "followers",
            "source_X_per_S", "follower_X_per_S", "follower_X_per_attempt",
            "depth_per_Q", "coverage")
COUNTS = ("sources followers attempts Q U A X L E X_free financial financial_suppressed "
          "financial_reduced depth depth_units cash inventory cash_units inventory_units mixed "
          "no_depth missed submitted positive fills self_fills self_units sends zero_sends "
          "source_X follower_X buy_submitted buy_A buy_X hub_attempts hub_financial hub_sends").split()
DEPTH = ("best_bid_depth", "best_ask_depth", "bid_depth", "ask_depth")
LOW = [f"low_{asset}{k}" for k in (1, 5) for asset in ("cash", "shares", "either")]
MARKET = ["slots", "two_sided", "empty", "bid_only", "ask_only", "mid_halfcents_sum",
          "spread_cents_sum", *(k + "_sum" for k in DEPTH)]
ADDITIVE = [*COUNTS, *MARKET, *("t_" + k for k in LOW)]
HOLDINGS = ("free_cash", "reserved_cash", "free_shares", "reserved_shares",
            "cash_ss", "shares_ss", "wealth_ss")
INTEGERS = [*ADDITIVE, *HOLDINGS, "ever", "repeat", "longest_gap", "gap_count",
            "leading_gap", "trailing_gap"]
CONDITIONAL = ("first_bind", "earliest_bind", *PRIMARY, "financial_per_Q", "depth_per_Q",
               "per_attempt", "per_eligible", "source_X_per_S", "follower_X_per_S",
               "follower_X_per_attempt", "imbalance_submitted", "imbalance_A", "imbalance_X",
               "hub_attempts_share", "hub_financial_share", "hub_sends_share",
               "mid_price", "min_mid", "spread_cents", "depth_imbalance")


def ratio(a, b):
    return Fraction(a, b) if b else None


def mean(data):
    defined = [x for x in data if x is not None]
    return math.fsum(defined) / len(defined) if defined else None


def quantile(ordered, p):
    h = (len(ordered) - 1) * p
    j = int(h)
    if h == j:
        return ordered[j]
    return ordered[j] + (ordered[j+1] - ordered[j]) * (h-j)


def resamples(n, seed, count=PLAN["resamples"]):
    rng = random.Random(seed)
    return [bytes(rng.randrange(n) for _ in range(n)) for _ in range(count)]


def paired(values, draws=None):
    """Keep the original rank positions even if a particular contrast loses observations."""
    exact = [x for x in values if x is not None]
    pos, neg = sum(x > 0 for x in exact), sum(x < 0 for x in exact)
    n = len(exact)
    constant = bool(n and all(x == exact[0] for x in exact))
    xs = sorted(map(float, exact))
    avg = mean(xs)
    se = None
    if n > 1:
        se = 0.0 if constant else math.sqrt(math.fsum((x-avg)**2 for x in xs)/(n*(n-1)))
    q1, med, q3 = [quantile(xs, p) if n else None for p in (0.25, 0.5, 0.75)]
    lo = hi = valid_boot = empty_boot = None
    if draws is not None:
        data = [float(x) if x is not None else None for x in values]
        if n == 0:
            boots = []
        elif n == len(values):
            boots = [math.fsum(map(data.__getitem__, row))/n for row in draws]
        else:
            boots = [math.fsum(sample)/len(sample) for row in draws
                     if (sample := [data[i] for i in row if data[i] is not None])]
        valid_boot = len(boots)
        empty_boot = len(draws) - valid_boot
        if boots:
            boots.sort()
            lo, hi = quantile(boots, .025), quantile(boots, .975)
    return dict(valid=n, missing=len(values)-n, mean=avg, mcse=se, median=med, q1=q1, q3=q3,
                positive=pos, zero=n-pos-neg, negative=neg, sparse=int(n < 10 or pos+neg < 10),
                constant=int(constant), valid_boot=valid_boot, empty_boot=empty_boot, lo95=lo, hi95=hi)


def contrasts(long):
    """For the interaction use (joint minus inventory) minus (cash minus reference)."""
    result = {}
    for b in (PLAN["factorial"][:1] if long else PLAN["factorial"]):
        cash, inventory, joint = (b, G), (G, b), (b, b)
        result[f"cash_{b}"] = cash, REFERENCE
        result[f"inventory_{b}"] = inventory, REFERENCE
        result[f"side_{b}"] = cash, inventory
        result[f"joint_{b}"] = joint, REFERENCE
        result[f"interaction_{b}"] = joint, inventory, cash, REFERENCE
    if long:
        result["joint_5"] = (5, 5), REFERENCE
    else:
        result.update(wealth10500=((5, 100), (100, 5)),
                      wealth20000_cash=((50, 150), (100, 100)),
                      wealth20000_inventory=((150, 50), (100, 100)),
                      wealth20000_side=((50, 150), (150, 50)))
        for arm in ARMS[1:]:
            if (arm, REFERENCE) not in result.values():
                result[f"vs_G_{arm[0]}_{arm[1]}"] = arm, REFERENCE
    return result


def availability(losses):
    """Each entry is the set of missing path statuses required by one planned rank."""
    n = len(losses)
    return dict(planned=n, attempted=sum("unattempted" not in x for x in losses),
                complete=sum(not x for x in losses),
                **{k.replace("-", "_"): sum(k in x for x in losses) for k in LOSSES})


def matched(panel, times, arms, y):
    """Return rank-aligned tuples of levels, requiring exactly these times, arms and outcome."""
    losses, levels = [], []
    for block in panel:
        rows = [block[t, arm] for t, arm in product(times, arms)]
        missing = {r["status"] for r in rows} - {"complete"}
        losses.append(missing)
        if missing or any(r[y] is None for r in rows):
            levels.append(None)
        else:
            levels.append({t: tuple(block[t, a][y] for a in arms) for t in times})
    counts = availability(losses)
    counts["undefined"] = counts["complete"] - sum(row is not None for row in levels)
    return counts, levels


def sides(values):
    if len(values) == 2:
        return values
    joint, inventory, cash, ref = values
    left, right = joint - inventory, cash - ref
    if (cash - ref) + (inventory - ref) + (left - right) != joint - ref:
        raise ValueError("Interaction identity")
    return left, right


def difference(values):
    left, right = sides(values)
    return left - right


def contrast_stats(levels, t, draws):
    obs = [row[t] for row in levels if row is not None]
    matches = [sides(r[t]) if r else None for r in levels]
    terms = [pair for pair in matches if pair]
    stats = paired([pair[0]-pair[1] if pair else None for pair in matches], draws)
    stats.update(mean_left=mean(a for a, _ in terms), mean_right=mean(b for _, b in terms))
    if obs and len(obs[0]) == 4:
        for i, key in enumerate(("joint", "inventory", "cash", "reference")):
            stats["level_" + key] = mean(x[i] for x in obs)
        for i, key in enumerate(("joint", "inventory", "cash")):
            stats[key + "_change"] = mean(x[i] - x[3] for x in obs)
    elif obs:
        relative = [ratio(100*(a-b), b) for a, b in terms if b]
        stats.update(valid_pct=len(relative), mean_pct_change=mean(relative),
                     pct_change_in_means=100*stats["mean"]/stats["mean_right"]
                     if stats["mean_right"] else None)
    return stats


def compare(panel, times, long, draws, ctx, pairs, changes):
    """Times are either the window ends or cumulative endpoints within one study."""
    follow = long and ctx["kind"] == "cumulative"
    for name, arms in contrasts(long).items():
        for y in OUTCOMES:
            boot = draws if y in PRIMARY and ctx["kind"] == "cumulative" else None
            key = dict(ctx, comparison=name, outcome=y)
            if follow:
                all_counts, common = matched(panel, times, arms, y)
            for t in times:
                counts, available = matched(panel, [t], arms, y)
                stats = contrast_stats(available, t, boot)
                if t == times[0]:
                    early = stats
                pairs.append(dict(key, through=t, support="available", **counts, **stats))
                if not follow:
                    continue
                pairs.append(dict(key, through=t, support="common", **all_counts,
                                  **contrast_stats(common, t, boot)))
                if t == times[0]:
                    continue
                counts, both = matched(panel, [times[0], t], arms, y)
                for support, count, history in (("matched", counts, both), ("common", all_counts, common)):
                    baseline = [difference(row[times[0]]) if row else None for row in history]
                    later = [difference(row[t]) if row else None for row in history]
                    delta = [a-b if a is not None else None for a, b in zip(later, baseline, strict=True)]
                    changes.append(dict(key, through=t, support=support, **count,
                                        early_valid=early["valid"], early_all=early["mean"],
                                        late_valid=stats["valid"], late_all=stats["mean"],
                                        early_matched=mean(baseline), late_matched=mean(later),
                                        **paired(delta, boot)))


def activity(r):
    s, f, q, u, a, x = [r[k] for k in ("sources", "followers", "Q", "U", "A", "X")]
    n, constrained = r["attempts"], r["financial"]
    if (s + f != n or x != r["source_X"] + r["follower_X"] or not 0 <= x <= a <= u <= q
            or a != x + r["L"] + r["E"] or q-u != r["depth_units"]
            or u-a != r["cash_units"] + r["inventory_units"] or x + r["missed"] != r["X_free"]
            or constrained != r["financial_suppressed"] + r["financial_reduced"]
            or constrained != r["cash"] + r["inventory"] or constrained > n-r["no_depth"]):
        raise ValueError("Activity or execution decomposition")
    out = dict(F_per_S=ratio(f, s), X_per_S=ratio(x, s), financial_pp=ratio(100*(u-a), q),
               financial_per_Q=ratio(u-a, q), depth_per_Q=ratio(q-u, q),
               per_attempt=ratio(constrained, n), per_eligible=ratio(constrained, n-r["no_depth"]),
               source_X_per_S=ratio(r["source_X"], s), follower_X_per_S=ratio(r["follower_X"], s),
               follower_X_per_attempt=ratio(r["follower_X"], f))
    for k in ("submitted", "A", "X"):
        buy = r["buy_" + k]
        if not 0 <= buy <= r[k]:
            raise ValueError("Incoming buy total")
        out["imbalance_" + k] = ratio(2*buy-r[k], r[k])
    for k in ("attempts", "financial", "sends"):
        if not 0 <= r["hub_" + k] <= r[k]:
            raise ValueError("Degree group total")
        out["hub_" + k + "_share"] = ratio(r["hub_" + k], r[k])
    return out


def resources(r, owners=N):
    cash = r["free_cash"] + r["reserved_cash"]
    shares = r["free_shares"] + r["reserved_shares"]
    wealth = cash + 10000*shares
    out = dict(total_cash=cash, total_shares=shares, total_wealth=wealth,
               reserved_cash_fraction=ratio(r["reserved_cash"], cash),
               reserved_shares_fraction=ratio(r["reserved_shares"], shares))
    for asset, total in (("cash", cash), ("shares", shares), ("wealth", wealth)):
        ss = r[asset + "_ss"]
        out[asset + "_sd"] = math.sqrt(ss/owners)
        out[asset + "_hhi"] = ratio(owners*ss + total*total, owners*total*total)
    return out


def market(r):
    n, both, minimum = r["slots"], r["two_sided"], r["min_mid_halfcents"]
    if (n != both + r["empty"] + r["bid_only"] + r["ask_only"] or bool(minimum) != bool(both)
            or not max(r["leading_gap"], r["trailing_gap"]) <= r["longest_gap"] <= n-both):
        raise ValueError("Missing midpoint coverage")
    return dict(coverage=ratio(both, n), spread_cents=ratio(r["spread_cents_sum"], both),
                mid_price=ratio(r["mid_halfcents_sum"], 200*both),
                min_mid=ratio(minimum, 200) if both else None,
                depth_imbalance=r["imbalance_sum"]/(n-r["empty"]) if n > r["empty"] else None,
                **{k: ratio(r[k+"_sum"], n) for k in DEPTH},
                **{k+"_fraction": ratio(r[k], n) for k in ("empty", "bid_only", "ask_only")})


def record(row, length):
    status = row["status"]
    if status != "complete":
        if status not in LOSSES or not row["reason"] or any(row[k] for k in COUNTS):
            raise ValueError("Unclassified loss or incomplete outcome")
        stop = int(row["stop_slot"]) if status == "price-stopped" else None
        if stop is not None and not 1 <= stop <= int(row["through"]):
            raise ValueError("Price stop outside missing prefix")
        return dict(status=status, stop_slot=stop)
    r = {k: int(row[k]) for k in INTEGERS}
    if r["slots"] != length or min(r.values()) < 0:
        raise ValueError("Partial period or negative count")
    r["status"] = status
    r["first_bind"] = float(row["first_bind"]) if row["first_bind"] else None
    r["earliest_bind"] = int(row["earliest_bind"]) if row["earliest_bind"] else None
    r["imbalance_sum"] = float(row["imbalance_sum"])
    r["min_mid_halfcents"] = int(row["min_mid_halfcents"]) if row["min_mid_halfcents"] else None
    r.update(activity(r), **resources(r), **market(r))
    for k in LOW:
        r[k] = ratio(r["t_" + k], N*length)
    return r


def gaps(windows):
    """Join spells that straddle one or more successive window boundaries."""
    longest = trailing = count = 0
    for w in windows:
        head, tail = w["leading_gap"], w["trailing_gap"]
        longest = max(longest, w["longest_gap"], trailing + head)
        count += w["gap_count"] - int(trailing > 0 and head > 0)
        trailing = trailing + tail if tail == w["slots"] else tail
    return longest, count


def check_totals(endpoint, windows):
    if any(w["status"] != "complete" for w in windows):
        raise ValueError("Missing constituent window")
    for k in ADDITIVE:
        if sum(w[k] for w in windows) != endpoint[k]:
            raise ValueError(f"Window sum {k}")
    if any(windows[-1][k] != endpoint[k] for k in HOLDINGS):
        raise ValueError("Closing holdings")
    if gaps(windows) != (endpoint["longest_gap"], endpoint["gap_count"]):
        raise ValueError("Cumulative midpoint spells")


def inputs(folder, name):
    cumulative = name == "endpoints"
    table = {}
    with (folder / (name+".csv")).open(newline="", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            t = int(row["through"])
            key = int(row["seed"]), t, (int(row["BC"]), int(row["BS"]))
            if key in table:
                raise ValueError(f"Duplicate {key}")
            table[key] = record(row, t if cumulative else PERIOD)
    expected = {(seed, t, arm) for seed in SEEDS for arm in ARMS
                for t in (STEPS if cumulative else range(PERIOD, STEPS[-1]+1, PERIOD))
                if t <= STEPS[0] or (seed in LONG_SEEDS and arm in LONG)}
    if table.keys() != expected:
        raise ValueError(f"{name} key coverage")
    return table


def read_tables(folder):
    endpoints, windows = [inputs(folder, name) for name in ("endpoints", "windows")]
    stops = {}
    for (seed, _, arm), r in windows.items():
        if r["status"] == "price-stopped":
            stops[seed, arm] = r["stop_slot"]
    for data in (windows, endpoints):
        for (seed, t, arm), r in data.items():
            stop = stops.get((seed, arm))
            if stop and t >= stop and (r["status"] != "price-stopped" or r["stop_slot"] != stop):
                raise ValueError("Inconsistent status at or after rejection")
    for (seed, t, arm), r in endpoints.items():
        w = [windows[seed, h, arm] for h in range(PERIOD, t+1, PERIOD)]
        if r["status"] != w[-1]["status"]:
            raise ValueError("Endpoint and closing window availability")
        if r["status"] == "complete":
            check_totals(r, w)
    return endpoints, windows


def level(rows):
    ok = [r for r in rows if r["status"] == "complete"]
    stats = availability([set() if r["status"] == "complete" else {r["status"]} for r in rows])
    stops = [r["stop_slot"] for r in rows if r["status"] == "price-stopped"]
    stats.update(earliest_stop=min(stops, default=None), mean_stop=mean(stops))
    for k in COUNTS:
        stats["sum_" + k] = sum(r[k] for r in ok) if ok else None
    for k in ("financial", "cash", "inventory"):
        stats[k + "_binding"] = sum(r[k] > 0 for r in ok) if ok else None
    stats["n_gap"] = sum(r["longest_gap"] > 0 for r in ok)
    stats["max_gap"] = max((r["longest_gap"] for r in ok), default=None)
    stats["lowest_mid"] = min((r["min_mid"] for r in ok if r["min_mid"] is not None), default=None)
    for k in CONDITIONAL:
        stats["n_" + k] = sum(r[k] is not None for r in ok)
    for k in (ok[0] if ok else CONDITIONAL):
        if k not in {"status", "min_mid_halfcents", "imbalance_sum"} and not k.startswith("t_"):
            stats[k] = mean(r[k] for r in ok)
    return stats


def write(folder, name, rows):
    def render(x):
        if isinstance(x, (float, Fraction)):
            if not math.isfinite(x):
                raise ValueError("Nonfinite statistic")
            return format(float(x), ".12g")
        return x

    columns = list(dict.fromkeys(k for row in rows for k in row))
    with (folder / (name+".csv")).open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=columns, lineterminator="\n")
        writer.writeheader()
        for row in rows:
            writer.writerow({k: render(x) for k, x in row.items()})


def build(compact: Path, dest: Path):
    if compact.resolve() == dest.resolve():
        raise ValueError("Use a separate summary directory")
    endpoints, windows = read_tables(compact)
    levels, pairs, changes = [], [], []
    for study, seeds, arms, steps in (("short", SEEDS, ARMS, STEPS[:1]),
                                     ("long", LONG_SEEDS, LONG, STEPS)):
        draws = resamples(len(seeds), PLAN[study + "_seed"])
        for kind, data, times in (("cumulative", endpoints, steps),
                                  ("window", windows, range(PERIOD, steps[-1]+1, PERIOD))):
            context = dict(study=study, kind=kind)
            panel = [{(t, a): data[s, t, a] for t, a in product(times, arms)} for s in seeds]
            for t, arm in product(times, arms):
                stats = level([block[t, arm] for block in panel])
                levels.append(dict(context, through=t, BC=arm[0], BS=arm[1], **stats))
            compare(panel, times, study == "long", draws, context, pairs, changes)
    dest.mkdir(parents=True, exist_ok=True)
    for name, rows in (("levels", levels), ("pairs", pairs), ("changes", changes)):
        write(dest, name, rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compact", type=Path)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    build(args.compact, args.dest)
