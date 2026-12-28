"""Reconcile IIb detailed paths and verify the resulting compact tables offline."""
import csv
import hashlib
import itertools
import re
import struct
import sys
from collections import Counter, defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from funding_dynamics import audit as pilot
from funding_dynamics.audit import (ADMISSION, BALANCES, FLOW, ORIGINS, OWNERS, PERIOD,
                                    SIDES, WINDOWS, keyed, numbers, require)
from opening_study.audit import rows
from paired_funding.design import BUDGET

KINDS = ("limit", "market")
GROUPS = {"4-5": (4, 5), "6-9": (6, 9), "10-19": (10, 19), "20+": (20, 999)}
OR_ALL = (*ORIGINS, "all")
DETAILS = ("accounts.csv", "examples.csv", "flow.csv", "market.csv", "metrics.csv", "owner.csv")
METRICS = ("run_id seed volume regime method clock last_id highest_id live book_hash owners_hash "
           "accounts_hash queued pending_followers processed queue_hash events mid_hash event_hash "
           "tie_hash peak enqueued contested cutoff sources followers attempts fills financial sends "
           "submitted full_checks touched_checks owner_checks source_hash model_hash sign_hash trace_hash").split()
ACTIVITY = [*FLOW, "no_depth", "financial_suppressed"]
CANCELLATIONS = ["cancel_attempts", "cancelled"]
ZERO_SENDS = ["zero_sends_limit", "zero_sends_market"]
CELL = "attempts no_depth financial financial_suppressed cash_units inventory_units depth depth_units mixed".split()
DEGREE = "attempts no_depth financial financial_suppressed suppressed sends".split()
EXPOSURE = ["t_low_either1", "t_low_either5"]
LOW = [f"t_low_{side}{size}" for size in (1, 5) for side in ("cash", "shares", "either")]
MARKET = ("slots two_sided bid_only ask_only empty longest_gap spread_cents_sum best_bid_depth_sum "
          "best_ask_depth_sum bid_depth_sum ask_depth_sum").split()
RUN = [*METRICS, "details_hash", "source_counts_hash", "ever", "repeat", "first_bind",
       *LOW, *MARKET, *CANCELLATIONS, *(k for k in ACTIVITY if k not in METRICS)]
FIELDS = {
    "runs": RUN,
    "origins": ["run_id", "origin", *ACTIVITY, *ZERO_SENDS],
    "cells": ["run_id", "origin", "kind", "side", *CELL],
    "windows": ["run_id", "window", "sources", "followers", "Q", "U", "A", "X", "two_sided"],
    "degree": ["run_id", "origin", "group", "owners", "active", "ever", *DEGREE, *EXPOSURE],
    "resources": ["run_id", "window", *BALANCES[:4], "wealth_ss"],
}
TABLES = tuple(k + ".csv" for k in FIELDS)


def details_hash(path: Path):
    lines = (f"{name}\t{pilot.hashed(path / name)}\n" for name in DETAILS)
    return hashlib.sha256("".join(lines).encode("ascii")).hexdigest()


def pick(r, fields):
    return {k: r[k] for k in fields}


def degree_map(compact):
    graph = compact / "network_D.csv"
    require(pilot.hashed(graph) == pilot.D_GRAPH, "graph hash")
    degrees = Counter()
    for a, b, _ in csv.reader(graph.read_text().splitlines()):
        degrees.update((int(a), int(b)))
    groups = {g: [i for i in OWNERS if lo <= degrees[i] <= hi] for g, (lo, hi) in GROUPS.items()}
    require(sum(map(len, groups.values())) == 1000, "degree groups")
    return degrees, groups


def starts(compact):
    records = list(rows(compact / "manifest.csv"))
    return keyed((r for r in records if r["reused"] == "0"), lambda r: r["run_id"],
                 {r["run_id"] for r in records}, "physical starts")


def flows(folder, b):
    # Keep IIa's complete grid including empty strata. Add the IIb side and kind totals here.
    dims = ("window", "origin", "kind", "side", "admission", "low", "no_depth")
    flags = ("",) if b is None else ("0", "1")
    expected = itertools.product(map(str, WINDOWS), ORIGINS, KINDS, SIDES, ADMISSION, flags, ("0", "1"))
    detail = keyed(rows(folder / "flow.csv"), lambda r: tuple(r[k] for k in dims), expected, "flow")
    totals, cells = defaultdict(Counter), defaultdict(Counter)
    for (w, origin, kind, side, admission, _, _), r in detail.items():
        c = pilot.check_flow(r, b)
        c["financial_suppressed"] = c["financial"] if admission == "suppressed" else 0
        require(c["financial_suppressed"] == c["suppressed"] - c["no_depth"], "suppression", r)
        c["zero_sends_" + kind] = c["zero_sends"]
        cells[origin, kind, side].update(c)
        for t in (int(w), 0):
            totals[t, origin].update(c)
            totals[t, "all"].update(c)
    pilot.check_examples(folder, detail, b)
    return totals, cells


def accounts(folder, b, start, meta):
    """Check all owner balances, including implied opening commitments on unrestricted books."""
    detail = keyed(rows(folder / "accounts.csv"), lambda r: (int(r["window"]), int(r["owner"])),
                   itertools.product(range(5), OWNERS), "accounts")
    resources, low = [], Counter()
    for w in range(5):
        acc = Counter()
        digest, commitments = hashlib.sha256(), hashlib.sha256()
        for i in OWNERS:
            r = detail[w, i]
            pilot.check_account(r, b)
            require(int(r["through"]) == w * PERIOD, "account time")
            cash, shares = int(r["cash_flow"]), int(r["share_flow"])
            acc["cash_flow"] += cash
            acc["share_flow"] += shares
            if not w:
                c, s = int(r["bid_cents"]), int(r["ask_units"])
                require(cash == shares == 0, "opening flow")
                commitments.update(struct.pack("<qq", c, s))
                acc["bid_cents"] += c
                acc["ask_units"] += s
                acc["committed_owners"] += c + s > 0
            if b is None:
                continue
            if w in (0, 4):
                digest.update(struct.pack("<6q", *(int(r[k]) for k in BALANCES)))
            for k in BALANCES[:4]:
                acc[k] += int(r[k])
            acc["wealth_ss"] += (int(r["wealth"]) - 20000 * b) ** 2
            for k in LOW:
                low[k] += int(r[k])
        require(acc["cash_flow"] == acc["share_flow"] == 0, "resource conservation", w)
        if w == 0:
            pilot.opening.check(start, commitment_hash=commitments.hexdigest(),
                                accounts_hash=digest.hexdigest() if b else None,
                                **pick(acc, ["bid_cents", "ask_units", "committed_owners"]))
        if w == 4:
            require(meta["accounts_hash"] == (digest.hexdigest() if b else ""), "closing accounts hash")
        if b:
            resources.append(dict(window=w, **pick(acc, FIELDS["resources"][2:])))
    return resources, detail, {k: low[k] if b else None for k in LOW}


def degree_rows(activity, holdings, b, groups):
    for group, ids in groups.items():
        exposure = {k: sum(int(holdings[w, i][k]) for i in ids for w in WINDOWS) if b else None
                    for k in EXPOSURE}
        for origin in OR_ALL:
            owners = [activity[0, origin, i] for i in ids]
            sums = {k: sum(r[k] for r in owners)
                    for k in ("attempts", "no_depth", "financial", "submitted", "sends")}
            suppressed = sums["attempts"] - sums.pop("submitted")
            yield dict(group=group, origin=origin, owners=len(ids),
                       active=sum(r["attempts"] > 0 for r in owners),
                       ever=sum(r["financial"] > 0 for r in owners), suppressed=suppressed,
                       financial_suppressed=suppressed - sums["no_depth"], **sums, **exposure)


def trajectory(folder, start, degrees, groups):
    meta, = rows(folder / "metrics.csv")
    require(meta.keys() == set(METRICS), "metrics fields", meta.keys() ^ set(METRICS))
    b = BUDGET[start["regime"]]
    totals, cells = flows(folder, b)
    activity = pilot.activities(folder, degrees, totals, b)
    resources, holdings, low = accounts(folder, b, start, meta)
    pilot.market(folder)
    market = {int(r["window"]): numbers(r, MARKET) for r in rows(folder / "market.csv")}
    src = hashlib.sha256()
    for w, i in itertools.product(WINDOWS, OWNERS):
        r = activity[w, "source", i]
        src.update(struct.pack("<3q", r["attempts"], r["Q"], r["cancel_attempts"]))
    all_owners = pilot.participation([activity[0, "all", i] for i in OWNERS])
    counts = dict(sources=totals[0, "source"]["attempts"], followers=totals[0, "follower"]["attempts"],
                  **pick(totals[0, "all"], ACTIVITY + CANCELLATIONS))
    for k in counts.keys() & meta.keys():
        require(counts[k] == int(meta[k]), "metric vs flow", k)
    run = dict(meta, **counts, **market[0], **low, ever=all_owners["bound"], repeat=all_owners["repeat_bound"],
               first_bind=all_owners["first_bind"], source_counts_hash=src.hexdigest(),
               details_hash=details_hash(folder))
    return {
        "runs": [run],
        "resources": resources,
        "degree": degree_rows(activity, holdings, b, groups),
        "origins": [dict(origin=o, **pick(totals[0, o], ACTIVITY + ZERO_SENDS)) for o in ORIGINS],
        "cells": [dict(origin=o, kind=k, side=s, **pick(cells[o, k, s], CELL))
                  for o, k, s in itertools.product(ORIGINS, KINDS, SIDES)],
        "windows": [dict(window=w, sources=totals[w, "source"]["attempts"],
                         followers=totals[w, "follower"]["attempts"], two_sided=market[w]["two_sided"],
                         **pick(totals[w, "all"], ("Q", "U", "A", "X"))) for w in WINDOWS],
    }


def build(paths: dict[str, Path], compact_dir: Path):
    """Rebuild in manifest order, independent of how the jobs were batched."""
    registered = starts(compact_dir)
    degrees, groups = degree_map(compact_dir)
    require(paths and paths.keys() <= registered.keys(), "path coverage")
    tables = defaultdict(list)
    for uid, start in registered.items():
        if uid not in paths:
            continue
        try:
            for name, records in trajectory(paths[uid], start, degrees, groups).items():
                for r in records:
                    require(r.get("run_id", uid) == uid, "physical ID")
                    tables[name].append(dict(r, run_id=uid))
        except Exception as exc:
            raise ValueError(f"Detailed path {uid}") from exc
    for name, fields in FIELDS.items():
        with (compact_dir / (name + ".csv")).open("w", newline="") as out:
            writer = csv.DictWriter(out, fields, lineterminator="\n")
            writer.writeheader()
            writer.writerows(tables[name])
    verify(compact_dir, paths)


def quantities(r):
    q, u, a, x = (int(r[k]) for k in ("Q", "U", "A", "X"))
    require(0 <= x <= a <= u <= q, "quantity bounds")
    return q, u, a, x


def constraints(c):
    n, z, f = c["attempts"], c["no_depth"], c["financial"]
    require(c["financial_suppressed"] <= f <= n - z, "constraint eligibility")
    if "suppressed" in c:
        require(c["suppressed"] == z + c["financial_suppressed"], "financial suppression")


def check_activity(c, b):
    """Check totals across admissions, sides and kinds, without assuming a single stratum."""
    q, u, a, x = quantities(c)
    n = c["attempts"]
    constraints(c)
    require(a == x + c["L"] + c["E"] and x <= c["X_free"] <= u and
            c["missed"] == c["X_free"] - x <= u - a, "execution units")
    require(q - u == c["depth_units"] and u - a == c["cash_units"] + c["inventory_units"] and
            (b is not None or q == a), "loss units")
    for cause in ("cash", "inventory", "depth"):
        loss = c[cause + "_units"]
        require(loss >= c[cause] and bool(loss) == bool(c[cause]), "loss incidence", cause)
    require(c["cash"] == c["cash_only"] + c["mixed"] and
            c["inventory"] == c["inventory_only"] and c["financial"] == c["cash"] + c["inventory"]
            and c["no_depth"] <= c["depth_only"] and c["depth"] == c["depth_only"] + c["mixed"]
            and c["none"] == c["full"] and c["none"] + c["financial"] + c["depth_only"] == n,
            "cause totals")
    require(q >= n and u >= n - c["no_depth"] and a >= c["submitted"] and
            bool(n) == bool(q) and bool(a) == bool(c["submitted"]) and
            n == sum(c[k] for k in ADMISSION) and
            n - c["suppressed"] == c["submitted"] == c["positive"] + c["zero_fill"], "admission")
    require(c["positive_buys"] + c["positive_sells"] == c["positive"] <= c["fills"] <= x and
            bool(c["positive"]) == bool(x) == bool(c["value_cents"]) and
            c["self_aggressors"] <= min(c["positive"], c["self_fills"]) and
            c["self_fills"] <= c["fills"] and c["self_fills"] <= c["self_units"] <= x, "fills")
    require(c["suppressed_sends"] == 0 and c["zero_sending"] <= c["zero_fill"] and
            c["zero_sending"] <= c["sending"] <= c["submitted"] and
            c["sending"] - c["zero_sending"] <= c["positive"] and
            c["zero_sending"] <= c["zero_sends"] <= c["sends"] and
            c["sending"] <= c["sends"] and bool(c["sending"]) == bool(c["sends"]) and
            bool(c["zero_sending"]) == bool(c["zero_sends"]), "sends")


def check_messages(c):
    require(c["clock"] == 72000 < c["cutoff"] and c["full_checks"] == 5 and
            c["owner_checks"] == 5000 + c["touched_checks"] and
            c["last_id"] >= c["highest_id"] >= c["volume"] and
            (c["highest_id"] >= c["volume"] + 1 + c["submitted"] if c["submitted"]
             else c["highest_id"] == c["volume"]) and
            c["last_id"] == c["volume"] + 1 + c["attempts"], "horizon or attempted ID")
    require(c["sources"] + c["followers"] == c["attempts"] and
            c["sends"] == c["followers"] + c["pending_followers"] and
            c["enqueued"] == c["processed"] + c["queued"] and
            c["peak"] >= c["queued"] == 3000 + c["pending_followers"] and
            c["contested"] <= c["processed"] and c["cancelled"] <= c["cancel_attempts"] and
            c["live"] + c["cancelled"] <= c["volume"] + c["L"] and
            c["processed"] == c["attempts"] + c["cancel_attempts"] + c["fills"] and
            c["events"] == c["submitted"] + c["cancelled"] + c["fills"], "event or message identity")


def check_coverage(c):
    both = c["two_sided"]
    missing = c["bid_only"] + c["ask_only"] + c["empty"]
    require(c["slots"] == c["clock"] == both + missing and
            int(missing > 0) <= c["longest_gap"] <= missing and
            c["spread_cents_sum"] >= both, "market slots")
    for side in ("bid", "ask"):
        require(c[side + "_depth_sum"] >= c["best_" + side + "_depth_sum"] >= both + c[side + "_only"],
                "depth sums")


def check_sum(rows_, total, fields):
    for k in fields:
        require(sum(int(r[k]) for r in rows_) == int(total[k]), "subtotal", k)


def check_cells(records, origin, b):
    check_sum(records, origin, CELL)
    for r in records:
        c = numbers(r, CELL)
        constraints(c)
        buy = r["side"] == "buy"
        require(not c["inventory_units" if buy else "cash_units"] and
                c["financial"] >= c["mixed"] and c["depth"] >= c["no_depth"] + c["mixed"] and
                c["attempts"] >= c["financial"] + c["depth"] - c["mixed"] and
                c["depth_units"] >= c["depth"] and
                c["cash_units"] + c["inventory_units"] >= c["financial"], "side and cause")
        if not (b and buy and r["kind"] == "market"):
            require(not c["depth_units"], "depth eligibility")
    for side, asset in (("buy", "cash"), ("sell", "inventory")):
        require(sum(int(r["financial"]) for r in records if r["side"] == side) == origin[asset],
                "financial side")


def check_degrees(records, groups, origins, c, b):
    by_key = keyed(records, lambda r: (r["origin"], r["group"]),
                   itertools.product(OR_ALL, GROUPS), "degree")
    for o in OR_ALL:
        subset = [by_key[o, g] for g in GROUPS]
        check_sum(subset, c if o == "all" else origins[o], DEGREE)
        if b:
            check_sum(subset, c, EXPOSURE)
        for g, ids in groups.items():
            r = by_key[o, g]
            v = numbers(r, ["owners", "active", "ever", *DEGREE])
            constraints(v)
            require(v["owners"] == len(ids) and v["active"] <= min(len(ids), v["attempts"])
                    and v["ever"] <= min(v["active"], v["financial"])
                    and bool(v["ever"]) == bool(v["financial"])
                    and bool(v["active"]) == bool(v["attempts"]), "participation")
            if b:
                require(0 <= int(r[EXPOSURE[0]]) <= int(r[EXPOSURE[1]]) <= len(ids) * 72000
                        and pick(r, EXPOSURE) == pick(by_key["all", g], EXPOSURE), "group exposure")
            else:
                require(all(not r[k] for k in EXPOSURE), "unrestricted exposure")
    for g in GROUPS:
        components = [by_key[o, g] for o in ORIGINS]
        check_sum(components, by_key["all", g], DEGREE)
        for k in ("ever", "active"):
            sizes = [int(r[k]) for r in components]
            require(max(sizes) <= int(by_key["all", g][k]) <= sum(sizes), "owner union", k)
    check_sum([by_key["all", g] for g in GROUPS], c, ["ever"])


def check_resources(records, run, start, b):
    by_window = keyed(records, lambda r: int(r["window"]), range(5) if b else [], "resources")
    if not b:
        require(all(not run[k] for k in LOW), "unrestricted capacity")
        return
    t = numbers(run, LOW)
    for size in (1, 5):
        x, y, z = (t[f"t_low_{side}{size}"] for side in ("cash", "shares", "either"))
        require(max(x, y) <= z <= min(72000000, x + y), "low capacity")
    require(all(t[k] <= t[k[:-1]+"5"] for k in LOW[:3]), "threshold order")
    for w, r in by_window.items():
        a = numbers(r, FIELDS["resources"][2:])
        require(a["free_cash"] + a["reserved_cash"] == 10000000 * b and
                a["free_shares"] + a["reserved_shares"] == 1000 * b, "total holdings")
        if not w:
            require(a["wealth_ss"] == 0 and r["reserved_cash"] == start["bid_cents"] and
                    r["reserved_shares"] == start["ask_units"], "opening holdings")


def check_source_pairing(paired, run, origin, cells, windows):
    by_kind = tuple((k, s, cells["source", k, s]["attempts"]) for k, s in itertools.product(KINDS, SIDES))
    signature = (run["source_hash"], run["source_counts_hash"], origin["attempts"], origin["Q"],
                 run["cancel_attempts"], by_kind, tuple(windows[w]["sources"] for w in WINDOWS))
    seed = int(run["seed"])
    require(paired.setdefault(seed, signature) == signature, "exogenous trajectories differ", seed)


def check_path(data, start, groups, paired):
    run, = data["runs"]
    require(pilot.key(run) == pilot.key(start), "physical key")
    b = BUDGET[run["regime"]]
    for k in RUN:
        if k.endswith("_hash"):
            require((run[k] == "" if not b and k == "accounts_hash" else
                     re.fullmatch("[0-9a-f]{64}", run[k])), "digest", k)
    numeric = [k for k in RUN if not k.endswith("_hash") and k not in
               ("run_id", "regime", "method", "first_bind") and (b or k not in LOW)]
    c = numbers(run, numeric)
    check_activity(c, b)
    check_messages(c)
    check_coverage(c)
    require(c["repeat"] <= c["ever"] and c["repeat"] + c["ever"] <= c["financial"]
            and bool(c["repeat"]) == (c["financial"] > c["ever"]), "repeat binding")
    require(1 <= int(run["first_bind"]) <= 72000 if c["financial"] else not run["first_bind"],
            "first binding time")
    origins = keyed(data["origins"], lambda r: r["origin"], ORIGINS, "origins")
    cells = keyed(data["cells"], lambda r: (r["origin"], r["kind"], r["side"]),
                  itertools.product(ORIGINS, KINDS, SIDES), "cells")
    check_sum(origins.values(), c, ACTIVITY)
    for o, r in origins.items():
        v = numbers(r, ACTIVITY + ZERO_SENDS)
        check_activity(v, b)
        require(c[o + "s"] == v["attempts"] and sum(v[k] for k in ZERO_SENDS) == v["zero_sends"],
                "origin counts")
        check_cells([cells[o, k, s] for k, s in itertools.product(KINDS, SIDES)], v, b)
    windows = keyed(data["windows"], lambda r: int(r["window"]), WINDOWS, "windows")
    check_sum(windows.values(), c, FIELDS["windows"][2:])
    for w in windows.values():
        v = numbers(w, FIELDS["windows"][2:])
        q, u, a, _ = quantities(v)
        require(q >= v["sources"] + v["followers"] and v["two_sided"] <= PERIOD and
                (b or q == u == a), "window coverage or attempts")
    check_degrees(data["degree"], groups, origins, c, b)
    check_resources(data["resources"], run, start, b)
    check_source_pairing(paired, run, origins["source"], cells, windows)


def verify(compact_dir: Path, paths=None):
    """Validate all physical paths in the manifest, or an explicit regeneration subset."""
    registered = starts(compact_dir)
    wanted = set(registered if paths is None else paths)
    require(wanted and wanted <= registered.keys(), "path coverage")
    _, groups = degree_map(compact_dir)
    by_path = {uid: defaultdict(list) for uid in wanted}
    for name, fields in FIELDS.items():
        path = compact_dir / (name + ".csv")
        with path.open(newline="") as f:
            require(next(csv.reader(f)) == fields, "table schema", name)
        for r in rows(path):
            require(r["run_id"] in wanted, "unexpected physical run", name, r["run_id"])
            by_path[r["run_id"]][name].append(r)
    paired = {}
    for uid, data in by_path.items():
        try:
            check_path(data, registered[uid], groups, paired)
        except Exception as exc:
            raise ValueError(f"Compact path {uid}: {exc}") from exc
