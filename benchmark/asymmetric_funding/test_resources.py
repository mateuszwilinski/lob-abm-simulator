"""Small analytical IIc accounting and market fixtures, without Julia or stored runs."""
import csv
import hashlib
import itertools
import math
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from asymmetric_funding import resources as r


def write(folder, name, fields, records):
    with (folder / name).open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields)
        writer.writeheader()
        writer.writerows(records)


def owner(w, i, bc, bs, dc, ds, bid, ask):
    c, s = 10000*bc+dc-bid, bs+ds-ask
    row = dict(window=w, through=w*r.PERIOD, owner=i, cash_flow=dc, share_flow=ds,
               bid_cents=bid, ask_units=ask, free_cash=c, free_shares=s,
               reserved_cash=bid, reserved_shares=ask, pending_cash=0, pending_shares=0,
               wealth=c+bid+10000*(s+ask))
    row.update(dict.fromkeys(r.EXPOSURE, 0))
    return row


def owners(bc, bs):
    # A buyer pays 102 and later reserves all but 98 cash. The seller
    # reserves all but one share. Owner 3 is idle throughout.
    rows = [owner(0, 1, bc, bs, 0, 0, 9900, 0), owner(0, 2, bc, bs, 0, 0, 0, 1),
            owner(0, 3, bc, bs, 0, 0, 0, 0), owner(1, 1, bc, bs, -10200, 1, 10000*bc-20000, 0),
            owner(1, 2, bc, bs, 10200, -1, 0, bs-2), owner(1, 3, bc, bs, 0, 0, 0, 0)]
    rows[3].update(t_low_cash1=17, t_low_cash5=17, t_low_either1=17, t_low_either5=17)
    rows[4].update(t_low_shares5=23, t_low_either5=23)
    return rows


def quotes(invalid):
    """Quote at 99.99/100.01 for valid slots, empty otherwise."""
    n = len(invalid)
    two = n - invalid.count("1")
    spells = [s for s in invalid.split("0") if s]
    return dict(slots=n, two_sided=two, bid_only=0, ask_only=0, empty=n-two,
                longest_gap=max(map(len, spells), default=0), spread_cents_sum=2*two,
                best_bid_depth_sum=two, best_ask_depth_sum=two, bid_depth_sum=two,
                ask_depth_sum=two, imbalance_sum=0,
                leading_gap=n-len(invalid.lstrip("1")), trailing_gap=n-len(invalid.rstrip("1")),
                gap_count=len(spells), min_mid_halfcents=20000 if two else None,
                mid_halfcents_sum=20000*two)


class Resources(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.opening = {1: (9900, 0), 2: (0, 1), 3: (0, 0)}
        self.enterContext(patch.object(r, "OWNERS", range(1, 4)))

    def fixture(self, rows, n=1, bc=50, bs=150):
        write(self.folder, "accounts.csv", r.ACCOUNT_HEADER, rows)
        market = [dict(window=w, through=w*r.PERIOD, **quotes("0"*r.PERIOD)) for w in range(1, n+1)]
        write(self.folder, "market.csv", ["window", "through", *r.MARKET], market)
        return r.read(self.folder, bc, bs, n, self.opening)

    def test_asset_concentration_and_reservations(self):
        for bc, bs in [(50, 150), (150, 50)]:
            rows = owners(bc, bs)
            [v], [total] = self.fixture(rows, bc=bc, bs=bs)
            self.assertEqual(v, total)
            self.assertEqual(set(v), set(r.FIELDS))
            self.assertEqual(v["reserved_cash"], 10000*bc - 20000)
            self.assertEqual(v["reserved_shares"], bs - 2)
            self.assertEqual(v["t_low_either5"], 40)
            self.assertEqual(v["t_low_either1"], 17)
            for name, mean, delta in [("cash", 10000*bc, 10200), ("shares", bs, 1),
                                      ("wealth", 2000000, 200)]:
                self.assertEqual(v[name+"_ss"], 2*delta**2)
                self.assertEqual(v[name+"_sd"], math.sqrt(2*delta**2/3))
                hhi = sum((x/(3*mean))**2 for x in (mean-delta, mean, mean+delta))
                self.assertAlmostEqual(v[name+"_hhi"], hhi)
            raw = b"".join(struct.pack("<6q", *(row[k] for k in r.BALANCES)) for row in rows[3:])
            self.assertEqual(v["accounts_hash"], hashlib.sha256(raw).hexdigest())
            with self.assertRaisesRegex(ValueError, "owner balance"):
                r.read(self.folder, bs, bc, 1, self.opening)

    def test_no_completed_window(self):
        rows = owners(50, 150)
        self.assertEqual(self.fixture(rows[:3], n=0), ([], []))
        with self.assertRaisesRegex(ValueError, "unexpected resource rows"):
            self.fixture(rows, n=0)

    def test_incomplete_or_corrupt_panel(self):
        for i, changes in [(0, dict(bid_cents=9700, reserved_cash=9700, free_cash=490300)),
                           (4, dict(pending_cash=1)), (4, dict(wealth=2000000)),
                           (3, dict(t_low_cash1=19)), (3, dict(t_low_cash5=3, t_low_either5=3)),
                           (3, dict(t_low_cash1=0, t_low_either1=0)),
                           (5, dict(cash_flow=1, free_cash=500001, wealth=2000001)),
                           (5, dict(owner=1))]:
            rows = owners(50, 150)
            rows[i].update(changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.fixture(rows)
        with self.assertRaisesRegex(ValueError, "account columns"):
            self.fixture(owners(50, 150)[:-1])

    def test_corrupt_compact(self):
        [v], _ = self.fixture(owners(50, 150))
        for field in ("cash_hhi", "wealth_sd", "reserved_cash", "longest_gap", "mid_halfcents_sum",
                      "t_low_shares1", "two_sided", "trailing_gap", "min_mid_halfcents"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                r.check(dict(v, **{field: v[field]+1}), 50, 150)

    def test_prefix_join_with_csv_strings(self):
        [v], _ = self.fixture(owners(50, 150))
        chunks = ("110011", "111111", "111111", "100010")
        windows = []
        for j, chunk in enumerate(chunks):
            w = dict(v, **quotes(chunk))
            w["accounts_hash"] = str(j)*64
            windows.append({k: str(x) if x is not None else "" for k, x in w.items()})
        total = r.combine(windows)
        self.assertEqual(total["accounts_hash"], "3"*64)
        self.assertEqual(total["wealth_ss"], v["wealth_ss"])
        self.assertEqual(total["t_low_cash1"], 68)
        self.assertEqual(total["longest_gap"], 15)
        self.assertEqual(total["gap_count"], 3)
        self.assertEqual({k: total[k] for k in r.MARKET}, quotes("".join(chunks)))

    def test_all_eight_slot_coverage_patterns(self):
        [v], _ = self.fixture(owners(50, 150))
        for bits in itertools.product("01", repeat=8):
            pattern = "".join(bits)
            records = [dict(v, **quotes(pattern[i:i+2])) for i in range(0, 8, 2)]
            actual = r.combine(records)
            expected = quotes(pattern)
            r._check_market(actual, 8)
            self.assertEqual({k: actual[k] for k in r.MARKET}, expected, pattern)

    def test_squares_beyond_signed_64_bits(self):
        with patch.object(r, "OWNERS", range(1, 1001)):
            # Every asset is held by one owner.
            ss = {k + "_ss": 1000 * 999 * mean**2 for k, mean in
                  (("cash", 50000000), ("shares", 5000), ("wealth", 100000000))}
            self.assertGreater(ss["wealth_ss"], 2**63)
            result = r._dispersion(5000, 5000, ss)
            self.assertTrue(all(result[k + "_hhi"] == 1 for k in r.ASSETS))


if __name__ == "__main__":
    unittest.main()
