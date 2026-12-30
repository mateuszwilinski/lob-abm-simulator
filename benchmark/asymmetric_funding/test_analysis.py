"""IIc arithmetic checks on synthetic paths only. Run with Python 3.11+."""
import csv
from fractions import Fraction
import math
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import analyze as a
else:
    import analyze as a


class Statistics(unittest.TestCase):
    def test_signed_changes(self):
        # Mean 1, sample variance 7. Missing ranks stay out of both paired levels.
        levels = [{1: r} if r else None for r in [(1, 3), (3, 3), None, (5, 5), (2, 0), (9, 4)]]
        s = a.contrast_stats(levels, 1, None)
        self.assertEqual([s[k] for k in ("valid", "missing", "mean", "q1", "median", "q3")],
                         [5, 1, 1, 0, 0, 2])
        self.assertEqual([s[k] for k in ("positive", "zero", "negative")], [2, 2, 1])
        self.assertAlmostEqual(s["mcse"], math.sqrt(7/5))
        self.assertEqual((s["mean_left"], s["mean_right"]), (4, 3))
        self.assertEqual(s["valid_pct"], 4)
        self.assertAlmostEqual(s["mean_pct_change"], (125-200/3)/4)
        self.assertAlmostEqual(s["pct_change_in_means"], 100/3)
        self.assertEqual(a.quantile([0, 1, 2, 5], .75), 2.75)

    def test_bootstrap(self):
        for n, seed, first in ((100, 140502, [32, 1, 84, 2, 82, 72, 31, 0]),
                               (25, 140503, [19, 15, 0, 2, 12, 24, 22, 13])):
            draws = a.resamples(n, seed)
            self.assertEqual((len(draws), len(draws[-1])), (10000, n))
            self.assertEqual(list(draws[0][:8]), first)
        # Means after filtering the middle rank are 0, 2, 4 and missing.
        draws = [[0, 0, 1], [2, 0, 1], [2, 1, 1], [1, 1, 1]]
        s = a.paired([0, None, 4], draws)
        self.assertEqual((s["valid_boot"], s["empty_boot"]), (3, 1))
        self.assertAlmostEqual(s["lo95"], .1)
        self.assertAlmostEqual(s["hi95"], 3.9)
        s = a.paired([None]*3, draws)
        self.assertEqual((s["empty_boot"], s["mean"], s["hi95"]), (4, None, None))
        self.assertIsNone(a.paired([0, None])["mcse"])
        s = a.paired([0, 0])
        self.assertEqual((s["mcse"], s["constant"], s["sparse"]), (0, 1, 1))

    def test_contrasts(self):
        f = Fraction
        # joint=2, inventory=4, cash=6, reference=10, interaction=+2.
        row = a.contrast_stats([{1: (2, 4, 6, 10)}], 1, None)
        self.assertEqual([row[k] for k in ("cash_change", "inventory_change", "mean", "joint_change")],
                         [-4, -6, 2, -8])
        self.assertEqual((row["mean_left"], row["mean_right"]), (-2, -4))
        self.assertEqual(a.difference((f(1, 10), f(2, 10), f(3, 10), f(4, 10))), 0)
        contrasts = a.contrasts(False)
        self.assertEqual(len(contrasts), 18)
        self.assertEqual(contrasts["side_5"], ((5, 5000), (5000, 5)))
        self.assertEqual(contrasts["wealth10500"], ((5, 100), (100, 5)))
        self.assertEqual(contrasts["wealth20000_cash"], ((50, 150), (100, 100)))
        self.assertEqual(contrasts["wealth20000_inventory"], ((150, 50), (100, 100)))
        self.assertEqual(contrasts["wealth20000_side"], ((50, 150), (150, 50)))
        self.assertEqual(set(a.contrasts(True)), {k for k in contrasts if k.endswith("_100")
                                                 and not k.startswith("vs_G")} | {"joint_5"})

    def test_unequal_support(self):
        def case(value):
            if isinstance(value, str):
                return {"status": value}
            return dict(status="complete", y=value)

        def block(*values):
            return {(1, arm): case(v) for arm, v in zip(a.ARMS[:4], values, strict=True)}

        panel = [block(10, 6, 4, 2), block(1, 1, "price-stopped", 0), block(2, None, 5, 7),
                 block("resource-blocked", 6, 2, "unresolved")]

        def stats(name):
            counts, levels = a.matched(panel, [1], a.contrasts(False)[name], "y")
            return dict(counts, **a.contrast_stats(levels, 1, None))

        cash, side, joint, interaction = map(stats, ("cash_100", "side_100", "joint_100", "interaction_100"))
        self.assertEqual((cash["complete"], cash["undefined"], cash["valid"], cash["mean"]), (3, 1, 2, -2))
        self.assertEqual((side["valid"], side["mean"]), (2, 3))
        self.assertEqual((joint["valid"], joint["price_stopped"]), (3, 0))
        self.assertEqual([interaction[k] for k in ("valid", "mean", "missing", "price_stopped",
                                                  "resource_blocked", "unresolved")], [1, 2, 3, 1, 1, 1])

    def test_finance_and_direction(self):
        r = dict.fromkeys(a.COUNTS, 0)
        idle = a.activity(r)
        self.assertTrue(all(v is None for v in idle.values()))
        r.update(sources=2, followers=3, attempts=5, Q=20, U=16, A=12, X=6, source_X=2,
                 follower_X=4, L=5, E=1, X_free=7, missed=1, depth_units=4, cash_units=3,
                 inventory_units=1, cash=1, inventory=1, financial=2, no_depth=1, submitted=3,
                 financial_suppressed=1, financial_reduced=1, buy_submitted=2, buy_A=3, buy_X=3,
                 hub_attempts=1, hub_financial=1)
        s = a.activity(r)
        self.assertEqual((s["F_per_S"], s["X_per_S"], s["financial_pp"]), (1.5, 3, 20))
        self.assertEqual(s["financial_per_Q"], Fraction(1, 5))
        self.assertEqual(s["depth_per_Q"], Fraction(1, 5))
        self.assertEqual((s["per_attempt"], s["per_eligible"]), (Fraction(2, 5), .5))
        self.assertEqual((s["source_X_per_S"], s["follower_X_per_attempt"]), (1, Fraction(4, 3)))
        self.assertEqual((s["imbalance_submitted"], s["imbalance_A"], s["imbalance_X"]),
                         (Fraction(1, 3), -.5, 0))
        self.assertEqual((s["hub_financial_share"], s["hub_sends_share"]), (.5, None))
        with self.assertRaisesRegex(ValueError, "decomposition"):
            a.activity(dict(r, follower_X=3))

    def test_dispersion(self):
        # Two owners have (10000 cents, 3 shares) and (30000 cents, 1 share).
        r = a.resources(dict(free_cash=30000, reserved_cash=10000, free_shares=1,
                             reserved_shares=3, cash_ss=200000000, shares_ss=2, wealth_ss=0), 2)
        self.assertEqual((r["reserved_cash_fraction"], r["reserved_shares_fraction"]), (.25, .75))
        self.assertEqual((r["cash_hhi"], r["shares_hhi"], r["wealth_hhi"]), (.625, .625, .5))
        self.assertEqual((r["cash_sd"], r["shares_sd"], r["wealth_sd"]), (10000, 1, 0))

    def test_slot_weighting(self):
        r = dict(slots=10, two_sided=4, empty=6, bid_only=0, ask_only=0, leading_gap=6,
                 trailing_gap=0, longest_gap=6, min_mid_halfcents=20001, mid_halfcents_sum=80008,
                 spread_cents_sum=12, best_bid_depth_sum=12, best_ask_depth_sum=8,
                 bid_depth_sum=20, ask_depth_sum=30, imbalance_sum=0)
        s = a.market(r)
        self.assertEqual((s["coverage"], s["spread_cents"], s["bid_depth"]), (Fraction(2, 5), 3, 2))
        self.assertEqual((s["min_mid"], s["mid_price"]), (Fraction(20001, 200), Fraction(10001, 100)))
        r.update(two_sided=0, empty=10, leading_gap=10, longest_gap=10, trailing_gap=10,
                 min_mid_halfcents=None, mid_halfcents_sum=0, spread_cents_sum=0)
        self.assertIsNone(a.market(r)["mid_price"])
        self.assertIsNone(a.market(r)["spread_cents"])

    def test_gap_and_window_totals(self):
        def window(head, tail):
            return dict(dict.fromkeys([*a.ADDITIVE, *a.HOLDINGS], 0), status="complete", slots=5,
                        sources=2, leading_gap=head, trailing_gap=tail, gap_count=1,
                        longest_gap=max(head, tail))
        ws = [window(0, 2), window(5, 5), window(5, 5), window(3, 0)]
        end = dict(window(0, 0), slots=20, sources=8, longest_gap=15)
        a.check_totals(end, ws)
        with self.assertRaisesRegex(ValueError, "spells"):
            a.check_totals(dict(end, longest_gap=5), ws)
        with self.assertRaisesRegex(ValueError, "sum sources"):
            a.check_totals(dict(end, sources=7), ws)

    def test_stop_boundary(self):
        r = dict(dict.fromkeys(a.COUNTS, ""), status="price-stopped", reason="fixture",
                 stop_slot="18000", through="18000")
        self.assertEqual(a.record(r, 18000)["stop_slot"], 18000)
        with self.assertRaisesRegex(ValueError, "outside"):
            a.record(dict(r, stop_slot="18001"), 18000)
        for change in (dict(sources="0"), dict(reason=""), dict(status="exception")):
            with self.assertRaisesRegex(ValueError, "Unclassified"):
                a.record(dict(r, **change), 18000)
        unavailable = a.level([a.record(r, 18000), dict(status="unattempted")])
        self.assertEqual((unavailable["complete"], unavailable["attempted"], unavailable["n_F_per_S"]),
                         (0, 1, 0))
        self.assertIsNone(unavailable["F_per_S"])
        self.assertIsNone(unavailable["sum_X"])


def fixture(folder):
    """Four short ranks. Three continue, one loses two endpoints, one loses three."""
    def rows(cumulative):
        for rank, seed in enumerate(a.SEEDS, 1):
            for arm in a.ARMS:
                last = 288000 if seed in a.LONG_SEEDS and arm in a.LONG else 72000
                stop = {(2, (100, 100)): 144001, (3, (100, 100)): 72001,
                        (4, (5, 100)): 72000}.get((rank, arm))
                # Followers per source in each successive 72k block.
                rates = [10*rank]*4
                if arm == (100, 100):
                    rates = {1: [4, 0, 8, 8], 2: [18]*4, 3: [36]*4, 4: [40]*4}[rank]
                for w in range(1, last//18000+1):
                    if cumulative and w % 4:
                        continue
                    t = 18000*w
                    key = dict(seed=seed, BC=arm[0], BS=arm[1], through=t)
                    if stop and t >= stop:
                        yield dict(key, stop_slot=stop, status="price-stopped", reason="fixture")
                        continue
                    s = w if cumulative else 1
                    f = 4*sum(rates[:w//4]) if cumulative else rates[(w-1)//4]
                    n, length = s+f, s*18000
                    yield dict(dict.fromkeys(a.INTEGERS, 0), **key, status="complete", slots=length,
                               two_sided=length, spread_cents_sum=length*2, imbalance_sum=0,
                               min_mid_halfcents=20000, mid_halfcents_sum=20000*length,
                               free_cash=10000000*arm[0], free_shares=1000*arm[1],
                               first_bind=None, earliest_bind=None,
                               sources=s, followers=f, attempts=n, sends=f, Q=n, U=n, A=n, X=n, X_free=n,
                               submitted=n, positive=n, fills=n, source_X=s, follower_X=f)

    a.write(folder, "endpoints", list(rows(True)))
    a.write(folder, "windows", list(rows(False)))


class Longitudinal(unittest.TestCase):
    def test_long_baseline_and_attrition(self):
        def samples(n, seed):
            return [[i]*n for i in range(n)]
        with tempfile.TemporaryDirectory() as work, patch.object(a, "SEEDS", [1, 2, 3, 4]), \
                patch.object(a, "LONG_SEEDS", [1, 2, 3]), patch.object(a, "resamples", samples):
            src = Path(work)
            dest = src/"summary"
            fixture(src)
            a.build(src, dest)

            def select(table, **keys):
                path = dest/(table+".csv")
                self.assertNotIn(b"\r", path.read_bytes())
                with path.open(newline="") as stream:
                    row, = [r for r in csv.DictReader(stream)
                            if all(r[k] == str(v) for k, v in keys.items())]
                    return row

            key = dict(comparison="joint_100", outcome="F_per_S", kind="cumulative")
            row = select("pairs", **key, study="short", through=72000, support="available")
            self.assertEqual((row["planned"], row["valid"], row["mean"]), ("4", "4", "-0.5"))
            row = select("changes", **key, through=144000, support="matched")
            self.assertAlmostEqual(float(row["early_all"]), -2/3)
            self.assertEqual([row[k] for k in ("planned", "valid", "early_matched", "late_matched",
                                               "mean", "empty_boot")], ["3", "2", "-4", "-5", "-1", "1"])
            row = select("changes", **key, through=144000, support="common")
            self.assertEqual([row[k] for k in ("valid", "early_matched", "late_matched", "mean")],
                             ["1", "-6", "-8", "-2"])
            for t, n in [(54000, 4), (72000, 3)]:
                row = select("levels", study="short", kind="window", BC=5, BS=100, through=t)
                self.assertEqual(int(row["complete"]), n)
            row = select("levels", study="long", kind="window", BC=100, BS=100, through=288000)
            self.assertEqual((row["complete"], row["price_stopped"], row["F_per_S"]), ("1", "2", "8"))
            path = src/"windows.csv"
            with path.open(newline="") as stream:
                rows = list(csv.DictReader(stream))
            a.write(src, "windows", rows+[rows[0]])
            with self.assertRaisesRegex(ValueError, "Duplicate"):
                a.read_tables(src)
            a.write(src, "windows", rows[:-1])
            with self.assertRaisesRegex(ValueError, "coverage"):
                a.read_tables(src)


if __name__ == "__main__":
    unittest.main()
