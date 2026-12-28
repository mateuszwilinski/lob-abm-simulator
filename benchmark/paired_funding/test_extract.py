"""Small synthetic paths. No Julia, workload files or simulated seeds required."""
import csv
import hashlib
import itertools
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import extract as e
else:
    import extract as e


def write(path, records):
    with path.open("w", newline="") as stream:
        writer = csv.DictWriter(stream, list(records[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(records)


def change(path, **values):
    records = list(e.rows(path))
    records[0].update(values)
    write(path, records)


def holdings(folder, b, x):
    # Three asks at 100. At t=1 owner 1 buys from owner 2 then, if possible, owner 3.
    records, hashes = [], {}
    for w in range(5):
        ledger = hashlib.sha256()
        for i in e.OWNERS:
            opening = {2: 2, 3: 1}.get(i, 0)
            s = {1: x, 2: -2, 3: 2-x}.get(i, 0) if w else 0
            c = -10000 * s
            reserved = opening + min(0, s)
            r = dict(window=w, through=w*e.PERIOD, owner=i, cash_flow=c, share_flow=s, bid_cents=0,
                     ask_units=reserved)
            r.update(dict.fromkeys((*e.BALANCES, "wealth", *("t_"+k for k in e.pilot.FLAGS)), ""))
            if b:
                free = (10000*b+c, b+s-reserved)
                balances = (*free, 0, reserved, 0, 0)
                ledger.update(struct.pack("<6q", *balances))
                r.update(zip(e.BALANCES, balances))
                r["wealth"] = b*20000
                for flag, low in zip(e.pilot.FLAGS, e.pilot.conditions(*free)):
                    r["t_"+flag] = e.PERIOD if low and w else 0
            records.append(r)
        hashes[w] = ledger.hexdigest() if b else ""
    write(folder/"accounts.csv", records)
    return hashes[0], hashes[4]


def fixture(root, arm):
    """The same source order has mixed loss when funded and one expiry when unrestricted."""
    uid = f"1-3-{arm}-common"
    folder = root/uid
    folder.mkdir()
    b = e.BUDGET[arm]
    x = 2 if b else 3
    opening, closing = holdings(folder, b, x)
    key = dict(run_id=uid, seed=1, volume=3, regime=arm, method="common")
    start = dict(key, reused=0, bid_cents=0, ask_units=3, committed_owners=2, accounts_hash=opening,
                 commitment_hash=hashlib.sha256(b"".join(struct.pack("<qq", 0, {2:2, 3:1}.get(i, 0))
                                                          for i in e.OWNERS)).hexdigest())
    qty = dict(Q=4, U=3 if b else 4, A=2 if b else 4, X=x, L=0, E=int(not b), X_free=3)
    fill = dict(fills=x, self_fills=0, value_cents=10000*x)
    status, cause = ("reduced", "mixed") if b else ("full", "none")
    write(folder/"examples.csv", [dict(origin="source", type="market", sender=0, kind=2, buy=1,
                                      admission=status, cause=cause, zero_propagated="false", limit=0,
                                      first_passive=2, first_passive_id=1, sends=0, cash=20000 if b else "",
                                      shares=2 if b else "", **qty, **fill)])
    detail = []
    dims = ("window", "origin", "kind", "side", "admission", "low", "no_depth")
    for d in itertools.product(e.WINDOWS, e.ORIGINS, e.KINDS, e.SIDES, e.ADMISSION,
                               (0, 1) if b else ("",), (0, 1)):
        r = dict(zip(dims, d), **dict.fromkeys(e.FLOW, 0))
        if d == (1, "source", "market", "buy", status, 1 if b else "", 0):
            r.update(attempts=1, positive=1, positive_buys=1, submitted=1, **qty, **fill)
            r[status] = r[cause] = 1
            if b:
                r.update(financial=1, depth=1, depth_units=1, cash=1, cash_units=1, missed=1)
        detail.append(r)
    write(folder/"flow.csv", detail)
    owners = []
    for i, w, o in itertools.product(e.OWNERS, e.WINDOWS, e.ORIGINS):
        r = dict(owner=i, degree=4, window=w, origin=o, cancel_attempts=0, cancelled=0, no_depth=0,
                 first_bind="", last_bind="", **dict.fromkeys(e.pilot.COMMON, 0))
        if i == w == 1 and o == "source":
            r.update(attempts=1, positive=1, submitted=1, financial=int(bool(b)), fills=x, **qty)
            if b:
                r.update(first_bind=1, last_bind=1)
        owners.append(r)
    write(folder/"owner.csv", owners)
    market = []
    for w in range(5):
        t = 18000 if w else 72000
        market.append(dict(window=w, through=18000*(w or 4), slots=t, two_sided=0, bid_only=0,
                           ask_only=t if b else 0, empty=0 if b else t, longest_gap=t,
                           spread_cents_sum=0, best_bid_depth_sum=0, best_ask_depth_sum=t if b else 0,
                           bid_depth_sum=0, ask_depth_sum=t if b else 0, imbalance_sum=-t if b else 0))
    write(folder/"market.csv", market)
    m = {k: "a"*64 if k.endswith("_hash") else 0 for k in e.METRICS}
    m.update(key, clock=72000, cutoff=72001, highest_id=5, last_id=5, queued=3000, peak=3000,
             accounts_hash=closing, processed=1+x, events=1+x, enqueued=3001+x, full_checks=5,
             touched_checks=10, owner_checks=5010, sources=1, attempts=1, submitted=1, fills=x,
             financial=int(bool(b)), live=3-x)
    write(folder/"metrics.csv", [m])
    return start


class TestExtract(unittest.TestCase):
    def test_details(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in e.DETAILS:
                (root/name).write_bytes(b"")
            before = e.details_hash(root)
            (root/"timing.csv").write_bytes(b"elapsed")
            self.assertEqual(e.details_hash(root), before)
            for name in e.DETAILS:
                (root/name).write_bytes(b"x")
                self.assertNotEqual(e.details_hash(root), before)
                (root/name).write_bytes(b"")

    def test_suppression_and_sends(self):
        c = dict.fromkeys(e.ACTIVITY, 0)
        c.update(attempts=3, Q=6, U=4, A=2, L=2, submitted=1, zero_fill=1, sending=1, sends=2,
                 zero_sending=1, zero_sends=2, depth_units=2, depth=1, depth_only=1, no_depth=1,
                 cash_units=2, cash=1, cash_only=1, financial=1, financial_suppressed=1, none=1,
                 full=1, suppressed=2)
        e.check_activity(c, 2)
        for k in ("financial_suppressed", "suppressed_sends", "zero_sends", "mixed", "X"):
            with self.assertRaises(ValueError):
                e.check_activity(dict(c, **{k: c[k]+1}), 2)

    def test_reconciliation_and_corruption(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            graph = root/"network_D.csv"
            graph.write_text("".join(f"{i},{(i-1+j)%1000+1},0.0625\n" for i in e.OWNERS for j in (1, 2)))
            starts = [fixture(root, arm) for arm in ("extreme", "unrestricted")]
            write(root/"manifest.csv", starts)
            paths = {r["run_id"]: root/r["run_id"] for r in starts}
            with patch.object(e.pilot, "D_GRAPH", e.pilot.hashed(graph)):
                e.build(paths, root)
                e.verify(root)
                a, b = e.rows(root/"runs.csv")
                self.assertEqual((a["mixed"], a["U"], a["A"], a["X"]), ("1", "3", "2", "2"))
                self.assertEqual((b["financial"], b["E"], b["first_bind"]), ("0", "1", ""))
                for table, field, value in (("runs", "source_hash", "b"*64), ("runs", "queued", 4000),
                                            ("origins", "X", 3), ("degree", "active", 8),
                                            ("resources", "free_cash", 1), ("windows", "Q", 9)):
                    file = root/(table+".csv")
                    prior = file.read_bytes()
                    change(file, **{field: value})
                    with self.assertRaises(ValueError, msg=field):
                        e.verify(root)
                    file.write_bytes(prior)
                first = paths[a["run_id"]]
                change(first/"accounts.csv", free_cash=1)
                with self.assertRaisesRegex(ValueError, "Detailed path"):
                    e.build(paths, root)


if __name__ == "__main__":
    unittest.main()
