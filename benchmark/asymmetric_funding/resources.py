"""Reconcile IIc's owner panels and join final-slot market statistics.

Balances and dispersions are closing snapshots. Cash and wealth are in
cents, shares in units. Time below a threshold is in owner-slots. Spread
sums are in cents, midpoint sums and minima in half-cents. Missing quotes
contribute zero displayed depth on the absent side, and no midpoint.
"""
import csv
import hashlib
import math
import operator
import re
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from funding_dynamics.audit import BALANCES, FLAGS, OWNERS, PERIOD, conditions, require

EXPOSURE = ["t_" + k for k in FLAGS]
ACCOUNT_HEADER = ["window", "through", "owner", "cash_flow", "share_flow",
                  "bid_cents", "ask_units", *BALANCES, "wealth", *EXPOSURE]
MARKET = ("slots two_sided bid_only ask_only empty longest_gap spread_cents_sum best_bid_depth_sum "
          "best_ask_depth_sum bid_depth_sum ask_depth_sum imbalance_sum leading_gap trailing_gap "
          "gap_count min_mid_halfcents mid_halfcents_sum").split()
ASSETS = ("cash", "shares", "wealth")
SQUARES = [k + "_ss" for k in ASSETS]
DERIVED = [k + suffix for k in ASSETS for suffix in ("_hhi", "_sd")]
FIELDS = [*BALANCES[:4], *SQUARES, *DERIVED, "accounts_hash", *EXPOSURE, *MARKET]
ADDITIVE = [*EXPOSURE, *(k for k in MARKET if k.endswith("_sum") and k != "imbalance_sum"),
            "slots", "two_sided", "bid_only", "ask_only", "empty"]
PACK = struct.Struct("<6q")


def _exposure(values, slots):
    """Check all three capacity screens including simultaneous shortfalls."""
    for offset in (0, 4, 8):
        cash, shares, either, both = values[offset:offset+4]
        require(0 <= both <= cash <= either <= slots and both <= shares <= either
                and cash + shares == either + both, "elapsed exposure", values)
        if offset:
            require(all(values[j-4] <= values[j] for j in range(offset, offset+4)),
                    "exposure thresholds", values)
    require(values[1] == values[5], "integer shares", values)


def _dispersion(bc, bs, row):
    # Under conservation, the means are the opening totals per owner.
    # Square the signed deviations in Python integers. The identity
    # sum(x^2) = ss + N*mean^2 avoids subtracting two rounded floats.
    n = len(OWNERS)
    result = {}
    for asset, mean in zip(ASSETS, (10000*bc, bs, 10000*(bc+bs))):
        ss = int(row[asset + "_ss"])
        require(0 <= ss <= n*(n-1)*mean**2, "dispersion", asset)
        result[asset + "_hhi"] = (ss + n*mean**2) / (n*mean)**2
        result[asset + "_sd"] = math.sqrt(ss/n)
    return result


def _accounts(records, bc, bs, w, opening):
    """Consume one complete snapshot in canonical owner order, including idle owners."""
    cash_ss = shares_ss = wealth_ss = 0
    free_cash = free_shares = reserved_cash = reserved_shares = 0
    elapsed = [0] * len(EXPOSURE)
    digest = hashlib.sha256()
    for owner in OWNERS:
        fields = next(records, [])
        require(len(fields) == len(ACCOUNT_HEADER), "account columns", w, owner)
        (window, through, i, dc, ds, bid, ask, c, s, rc, rs, pc, ps,
         wealth, *times) = map(int, fields)
        require(window == w and through == w*PERIOD and i == owner, "account key", w, owner)
        require(min(c, s, rc, rs) >= 0 and pc == ps == 0 and rc == bid and rs == ask
                and c + rc == 10000*bc + dc and s + rs == bs + ds
                and wealth == c + rc + 10000*(s + rs) == 10000*(bc + bs) + dc + 10000*ds,
                "owner balance", w, owner)
        if not w:
            require(dc == ds == 0 and (bid, ask) == opening[owner] and not any(times),
                    "opening holdings", owner)
        else:
            _exposure(times, PERIOD)
            # The last slot is part of this window. A zero or full elapsed
            # count fixes the corresponding closing balance test exactly.
            for duration, low in zip(times, conditions(c, s), strict=True):
                require(duration > 0 if low else duration < PERIOD, "closing exposure", w, owner)
            elapsed = list(map(operator.add, elapsed, times))
        free_cash += c
        free_shares += s
        reserved_cash += rc
        reserved_shares += rs
        cash_ss += dc**2
        shares_ss += ds**2
        wealth_ss += (dc + 10000*ds)**2
        digest.update(PACK.pack(c, s, rc, rs, pc, ps))
    result = dict(free_cash=free_cash, free_shares=free_shares, reserved_cash=reserved_cash,
                  reserved_shares=reserved_shares, cash_ss=cash_ss, shares_ss=shares_ss,
                  wealth_ss=wealth_ss, accounts_hash=digest.hexdigest(), **dict(zip(EXPOSURE, elapsed)))
    result.update(_dispersion(bc, bs, result))
    return result


def _minimum(value):
    return None if value in ("", None) else int(value)


def _market(row):
    m = {k: int(row[k]) for k in MARKET if k not in ("min_mid_halfcents", "imbalance_sum")}
    m["imbalance_sum"] = float(row["imbalance_sum"])
    m["min_mid_halfcents"] = _minimum(row["min_mid_halfcents"])
    return m


def _check_market(m, slots):
    two, bid, ask, empty = (m[k] for k in ("two_sided", "bid_only", "ask_only", "empty"))
    missing = slots - two
    require(slots == m["slots"] == two + bid + ask + empty and min(two, bid, ask, empty) >= 0,
            "market coverage")
    for side, only in (("bid", bid), ("ask", ask)):
        total, best = m[side + "_depth_sum"], m["best_" + side + "_depth_sum"]
        require(total >= best >= two + only and bool(total) == bool(two + only), "depth", side)
    require(abs(m["imbalance_sum"] - (bid - ask)) <= two + 1e-7, "imbalance")
    n, longest = m["gap_count"], m["longest_gap"]
    left, right = m["leading_gap"], m["trailing_gap"]
    low, total, spread = m["min_mid_halfcents"], m["mid_halfcents_sum"], m["spread_cents_sum"]
    if not two:
        require(low is None and total == spread == 0, "missing midpoint")
        require(n == 1 and left == right == longest == slots, "whole-window gap")
        return
    require(low is not None and low >= 3 and total >= two*low and spread >= two
            and total - spread >= 2*two and (total - spread) % 2 == 0
            and (two != 1 or low == total), "midpoint and spread")
    # With a valid quote in this interval, endpoint spells are disjoint.
    # Only the two-1 interior spaces between quotes can hold other spells.
    internal = n - (left > 0) - (right > 0)
    interior_time = missing - left - right
    require(0 <= left <= longest <= missing and 0 <= right <= longest
            and 0 <= internal < two and internal <= interior_time <= internal*longest
            and (longest == max(left, right) or
                 internal > 0 and interior_time >= longest + internal - 1), "gap lengths")


def check(record, bc, bs, slots=PERIOD):
    """Validate either a compact window or a compact cumulative record."""
    require(slots > 0 and bc > 0 and bs > 0, "time or budget")
    c, s, rc, rs = (int(record[k]) for k in BALANCES[:4])
    require(min(c, s, rc, rs) >= 0 and c + rc == len(OWNERS)*10000*bc
            and s + rs == len(OWNERS)*bs, "resource conservation")
    require(re.fullmatch("[0-9a-f]{64}", record["accounts_hash"]), "accounts digest")
    for k, expected in _dispersion(bc, bs, record).items():
        require(float(record[k]) == expected, "concentration or dispersion", k)
    _exposure([int(record[k]) for k in EXPOSURE], slots*len(OWNERS))
    _check_market(_market(record), slots)


def combine(window_records):
    """Build an inclusive prefix, joining gaps across any number of empty windows."""
    require(window_records, "empty prefix")
    last = window_records[-1]
    result = {k: int(last[k]) for k in (*BALANCES[:4], *SQUARES)}
    result.update({k: float(last[k]) for k in DERIVED})
    result["accounts_hash"] = last["accounts_hash"]
    result.update({k: sum(int(r[k]) for r in window_records) for k in ADDITIVE})
    result["imbalance_sum"] = math.fsum(float(r["imbalance_sum"]) for r in window_records)
    lows = (_minimum(r["min_mid_halfcents"]) for r in window_records)
    result["min_mid_halfcents"] = min((v for v in lows if v is not None), default=None)
    slots = leading = trailing = longest = count = 0
    for r in window_records:
        left, right, length = (int(r[k]) for k in ("leading_gap", "trailing_gap", "slots"))
        count += int(r["gap_count"]) - (trailing > 0 and left > 0)
        longest = max(longest, int(r["longest_gap"]), trailing + left)
        if leading == slots:
            leading += left
        trailing = trailing + length if right == length else right
        slots += length
    result.update(leading_gap=leading, trailing_gap=trailing, longest_gap=longest, gap_count=count)
    return result


def read(folder: Path, bc: int, bs: int, n: int, opening: dict):
    """Check the opening and exactly n completed windows. A stop may leave n=0."""
    require(0 <= n <= 16 and bc > 0 and bs > 0 and set(opening) == set(OWNERS), "path or owners")
    windows, cumulative = [], []
    with ((folder / "accounts.csv").open(newline="") as balances,
          (folder / "market.csv").open(newline="") as market):
        owners, quotes = csv.reader(balances), csv.reader(market)
        header = ["window", "through", *MARKET]
        require(next(owners, None) == ACCOUNT_HEADER and next(quotes, None) == header, "resource header")
        _accounts(owners, bc, bs, 0, opening)
        for w in range(1, n+1):
            values = next(quotes, [])
            require(len(values) == len(header) and values[:2] == [str(w), str(w*PERIOD)],
                    "market key", w)
            r = _accounts(owners, bc, bs, w, opening)
            r.update(_market(dict(zip(header, values))))
            check(r, bc, bs)
            windows.append(r)
            prefix = combine(windows)
            check(prefix, bc, bs, w*PERIOD)
            cumulative.append(prefix)
        require(next(owners, None) is None and next(quotes, None) is None, "unexpected resource rows")
    return windows, cumulative
