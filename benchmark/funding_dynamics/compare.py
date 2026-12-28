"""Find the first changed decision or fill in each controlled pair."""
import argparse
import csv
import hashlib
import heapq
import mmap
import struct
import tomllib
from collections import defaultdict, namedtuple
from pathlib import Path

Decision = namedtuple("Decision", """
    time owner sender kind buy order_id bid ask cash shares limit
    Q U A X L E X_free fills first_passive value_cents sends cancelled
    first_passive_id self_fills post_bid post_ask""")
PACK = struct.Struct("<27i")
SKIP = {"bid", "ask", "cash", "shares", "post_bid", "post_ask"}
KEYS = "seed volume regime".split()
COLUMNS = """contrast seed volume regime left right left_hash right_hash
decision time cause fields passive_id passive_cents left_owner right_owner
balance_decision balance_time balance_owner""".split()
WINDOW = ["contrast", *KEYS, "arm", "ordinal", *Decision._fields]


def check(condition, *info):
    if not condition:
        raise ValueError(*info)


def read(path):
    with path.open(newline="") as f:
        yield from csv.DictReader(f)


def save(path, columns, rows):
    with path.open("w", newline="") as f:
        writer = csv.writer(f, lineterminator="\n")
        writer.writerow(columns)
        writer.writerows(rows)


def pairs(root):
    paths, metadata = {}, {}
    for r in read(root/"manifest/manifest.csv"):
        key = tuple(r[k] for k in KEYS) + (r["method"],)
        check(key not in paths, "duplicate comparison key", key)
        run = paths[key] = r["run_id"]
        if run not in metadata:
            with (root/"runs"/run/"run_meta.toml").open("rb") as f:
                metadata[run] = tomllib.load(f)
        check(metadata[run]["identity"] == r["identity"], "different start", key)
    check(len(paths) == 56 and len(metadata) == 40, "comparison coverage")
    for (s, v, g, m), run in paths.items():
        if m == "natural":
            ref = paths[s, v, g, "common"]
            contrast = "ownership"
        elif g != "generous":
            ref = paths[s, v, "generous", "common"]
            contrast = "funding" if g != "unrestricted" else "policy"
        else:
            continue
        yield (contrast, s, v, g, ref, run, metadata[ref]["trace_hash"], metadata[run]["trace_hash"])


def openings(root):
    orders = defaultdict(dict)
    for r in read(root/"manifest/orders.csv"):
        k = tuple(r[f] for f in KEYS) + (r["method"],)
        orders[k][int(r["id"])] = (int(r["owner"]), int(r["bid"]), int(r["price_cents"]))
    return orders


def decision_count(root, run):
    with (root/"runs"/run/"run_meta.toml").open("rb") as f:
        meta = tomllib.load(f)
    return meta["processed"] - meta["fills"]


class Prefix:
    """Track only FIFO and residual sizes while decisions coincide.

    A changed passive owner can be *any* fill in the sweep. The decision
    tape explicitly carries only the first passive owner. Process X units,
    without recomputing admission, to identify any changed later credit.
    """
    def __init__(self, left, right):
        self.levels = [{}, {}]
        self.prices = [[], []]
        self.changed = {}
        for i, (owner, buy, price) in left.items():
            other, b, p = right[i]
            check((buy, price) == (b, p), "unequal opening lots", i)
            if owner != other:
                self.changed[i] = (i, price, owner, other)
            self.rest(i, buy, price, 1)

    def rest(self, i, side, price, qty):
        levels = self.levels[side]
        if price not in levels:
            levels[price] = {}
            heapq.heappush(self.prices[side], -price if side else price)
        levels[price][i] = qty

    def credit(self, r):
        if r.kind == 3:
            if r.cancelled:
                check(self.levels[r.buy][r.limit].pop(r.order_id) == r.cancelled,
                      "prefix cancellation", r)
            return
        side = 1 - r.buy
        levels, prices = self.levels[side], self.prices[side]
        moved, n, value, left = None, 0, 0, r.X
        while left:
            while not levels[abs(prices[0])]:
                del levels[abs(heapq.heappop(prices))]
            price = abs(prices[0])
            level = levels[price]
            i = next(iter(level))
            check(n or r.first_passive_id == i, "prefix priority", r)
            take = min(left, level[i])
            level[i] -= take
            if not level[i]:
                del level[i]
            if moved is None:
                moved = self.changed.get(i)
            n += 1
            left -= take
            value += take * price
        check((n, value) == (r.fills, r.value_cents), "prefix fills", r)
        if r.L:
            self.rest(r.order_id, r.buy, r.limit, r.L)
        return moved


def describe(a, b, moved):
    fields = [k for k in Decision._fields if k not in SKIP and getattr(a, k) != getattr(b, k)]
    if not fields and not moved:
        return None
    if a[:4] != b[:4]:
        cause = "selected_activation"
    elif a.kind == 3:
        cause = "cancellation_target"
    elif a.buy != b.buy or a.Q != b.Q or a.limit != b.limit:
        cause = "proposal"
    elif a.U != b.U:
        cause = "market_buy_depth_policy"
    elif a.A != b.A:
        cause = "cash" if a.buy else "inventory"
    elif moved:
        cause = "opening_passive_owner"
        fields.append("passive_owner")
    else:
        cause = "other_outcome"
    return cause, "|".join(fields), *(moved if moved else ("",)*4)


def record(tape, j):
    return Decision._make(PACK.unpack_from(tape, (j-1)*PACK.size))


def balance_differs(a, b):
    """Compare the same trader at the same time. Unavailable balances use -1."""
    return (a.time == b.time and a.owner == b.owner
            and min(a.cash, a.shares, b.cash, b.shares) >= 0
            and (a.cash != b.cash or a.shares != b.shares))


def inspect(key, orders, left, right):
    contrast, seed, volume, regime = key[:4]
    check(not len(left) % PACK.size and not len(right) % PACK.size, "partial decision", key)
    prefix = None
    if contrast == "ownership":
        prefix = Prefix(orders[seed, volume, regime, "common"], orders[seed, volume, regime, "natural"])
    hit, balance, windows = (), (), []
    for j in range(1, min(len(left), len(right))//PACK.size + 1):
        a, b = record(left, j), record(right, j)
        if not balance and balance_differs(a, b):
            balance = (j, a.time, a.owner)
        moved = prefix and prefix.credit(a)
        if moved or a[:6] != b[:6] or a[10:25] != b[10:25]:
            hit = (j, a.time, *describe(a, b, moved))
            break
    if not hit:
        check(len(left) == len(right), "truncated comparison", key)
    indices = sorted({z[0]+n for z in (hit, balance) if z for n in (-1, 0, 1)})
    for arm, tape in (("left",left), ("right",right)):
        for i in indices:
            if i > 0 and i*PACK.size <= len(tape):
                r = record(tape, i)
                cells = ["" if k in ("cash","shares") and v == -1 else v
                         for k,v in zip(Decision._fields,r)]
                windows.append((*key[:4], arm, i, *cells))
    return (*key, *(hit or ("","","equal","","","","","")), *(balance or ("",)*3)), windows


def check_signs(path, run, root):
    """One sign per executing aggressor. Include mixed and all-self trades."""
    h = hashlib.sha256()
    buys = sells = self_orders = 0
    with path.open("rb") as f:
        while chunk := f.read(4096*PACK.size):
            signs = bytearray()
            for row in PACK.iter_unpack(chunk):
                if row[14]:
                    check(row[3] in (1,2) and row[18] > 0, "execution", run)
                    buys += row[4]
                    sells += 1-row[4]
                    self_orders += row[24]>0
                    signs.append(255 if row[4] else 1)
            h.update(signs)
    folder = root/"runs"/run
    meta = tomllib.loads((folder/"run_meta.toml").read_text())
    check(h.hexdigest()==meta["sign_hash"], "sign sequence", run)
    totals = [sum(int(r[k]) for r in read(folder/"flow.csv"))
              for k in ("positive_buys","positive_sells","self_aggressors")]
    check(totals==[buys,sells,self_orders], "aggressor totals", run)


def generate(root):
    orders = openings(root)
    out = root/"comparison"
    out.mkdir(exist_ok=True)
    table, windows, seen = [], [], set()
    for key in pairs(root):
        a, b = key[4:6]
        for run, expected in zip((a, b), key[6:]):
            if run not in seen:
                with (root/"traces"/f"{run}.bin").open("rb") as f:
                    check(f.seek(0, 2) == PACK.size*decision_count(root,run), "trace length", run)
                    f.seek(0)
                    check(hashlib.file_digest(f, "sha256").hexdigest() == expected, "trace hash", run)
                check_signs(root/"traces"/f"{run}.bin",run,root)
                seen.add(run)
        if a == b:
            table.append((*key, "", "", "reused", *("",)*8))
            continue
        with (root/"traces"/f"{a}.bin").open("rb") as f, (root/"traces"/f"{b}.bin").open("rb") as g:
            with mmap.mmap(f.fileno(),0,access=mmap.ACCESS_READ) as left, mmap.mmap(
                    g.fileno(),0,access=mmap.ACCESS_READ) as right:
                r, w = inspect(key, orders, left, right)
        table.append(r)
        windows.extend(w)
    save(out/"first.csv", COLUMNS, table)
    save(out/"windows.csv", WINDOW, windows)


def verify(root):
    orders = openings(root)
    out = root/"comparison"
    rows = list(read(out/"first.csv"))
    windows = defaultdict(dict)
    for r in read(out/"windows.csv"):
        k = tuple(r[f] for f in COLUMNS[:4])
        loc = (r["arm"], int(r["ordinal"]))
        check(loc not in windows[k], "duplicate window", k, loc)
        windows[k][loc] = Decision(*(-1 if f in ("cash","shares") and not r[f] else int(r[f])
                                     for f in Decision._fields))
    check(len(rows) == 52 and sum(r["cause"] == "reused" for r in rows) == 16, "pair counts")
    for r, k in zip(rows, pairs(root), strict=True):
        check(tuple(r[f] for f in COLUMNS[:8]) == k, "bad pair or hash", k)
        check((k[4] == k[5]) == (r["cause"] == "reused"), "reuse", k)
        w = windows.pop(k[:4], {})
        j, i = int(r["decision"] or 0), int(r["balance_decision"] or 0)
        check(not i or not j or i <= j, "balance window", k)
        expected = {p+n for p in (i, j) if p for n in (-1, 0, 1) if p+n >= 1}
        sizes = dict(left=decision_count(root,k[4]), right=decision_count(root,k[5]))
        check(set(w) == {(arm,p) for arm,n in sizes.items() for p in expected if p<=n},
              "incomplete window", k)
        check(max(i,j) <= min(sizes.values()) and (j or sizes["left"] == sizes["right"]),
              "decision count", k)
        if i:
            a, b = w["left", i], w["right", i]
            check(balance_differs(a, b) and
                  (a.time, a.owner) == (int(r["balance_time"]), int(r["balance_owner"])),
                  "balance contrast", k)
        if not j:
            check(r["cause"] in ("equal", "reused") and
                  not any(r[f] for f in ("time","fields","passive_id","passive_cents","left_owner","right_owner")),
                  "unexplained comparison", k)
            continue
        a, b = w["left", j], w["right", j]
        moved = None
        if r["passive_id"]:
            check(k[0] == "ownership", "moved fill on fixed ownership", k)
            pid = int(r["passive_id"])
            one, buy, price = orders[(*k[1:4], "common")][pid]
            two, side, other_price = orders[(*k[1:4], "natural")][pid]
            check(one != two and buy == side != a.buy and price == other_price and a.X, "passive", k)
            moved = (pid, price, one, two)
        desc = describe(a, b, moved)
        check(desc and tuple(r[f] for f in COLUMNS[9:16]) == tuple(map(str, (a.time,*desc))),
              "window contrast", k)
    check(not windows, "unregistered pairs")
    print("Verified 28 ownership and 24 common-opening contrasts, including 16 reused trajectories.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--write", action="store_true", help="regenerate from temporary decision tapes")
    args = parser.parse_args()
    if args.write:
        generate(args.out)
    verify(args.out)
