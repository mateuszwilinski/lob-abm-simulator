"""Small artificial paths. Nothing in this test reads Julia output."""
from collections import defaultdict
from fractions import Fraction
import math
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

if __package__:
    from . import analyze as a
else:
    import analyze as a


class Statistics(unittest.TestCase):
    def test_matched_hand_table(self):
        # Left minus right. Complete pairs give [-2, 0, 0, 2, 5], mean 1, sample variance 7.
        left = [1, 3, 5, 2, 9, None, 100]
        right = [3, 3, 5, 0, 4, 8, None]
        stats = a.paired([a.minus(x, y) for x, y in zip(left, right, strict=True)])
        self.assertEqual([stats[k] for k in ("n", "valid", "mean", "median", "q1", "q3", "iqr")],
                         [7, 5, 1, 0, 0, 2, 2])
        self.assertAlmostEqual(stats["mcse"], math.sqrt(7/5))
        self.assertEqual([stats[k] for k in ("positive", "zero", "negative")], [2, 2, 1])

    def test_small_samples(self):
        self.assertIsNone(a.paired([None])["mean"])
        self.assertIsNone(a.paired([None, 2])["mcse"])
        ties = a.paired([0, 0])
        self.assertEqual([ties[k] for k in ("mean", "mcse", "constant", "sparse")], [0, 0, 1, 1])
        self.assertEqual(a.quantile([0, 1, 2, 5], .75), 2.75)

    def test_resampling(self):
        indices = a.resamples(100)
        self.assertEqual(len(indices), 10000)
        self.assertEqual(list(indices[0][:8]), [32, 1, 84, 2, 82, 72, 31, 0])
        # Entirely missing replicate drops out, remaining means are 0, 2, 4.
        stats = a.paired([0, 4, None], [[0, 0, 2], [1, 0, 2], [1, 2, 2], [2, 2, 2]])
        self.assertEqual(stats["valid_boot"], 3)
        self.assertAlmostEqual(stats["lo95"], .1)
        self.assertAlmostEqual(stats["hi95"], 3.9)

    def test_fractional_units(self):
        rows = [dict(sources=2, followers=1, Q=100, U=90, A=70, X=4),
                dict(sources=6, followers=9, Q=10, U=10, A=10, X=6),
                dict(sources=0, followers=0, Q=0, U=0, A=0, X=0)]
        stats = a.activity(rows)
        self.assertEqual((stats["n_S"], stats["n_Q"]), (2, 2))
        self.assertEqual(stats["F_per_S"], 1)
        self.assertEqual(stats["X_per_S"], 1.5)
        self.assertEqual(stats["financial_per_Q"], .1)
        self.assertEqual(stats["depth_per_Q"], .05)
        self.assertEqual((stats["sum_F"], stats["sum_S"]), (10, 8))
        self.assertIsNone(a.rates(rows[2])["F_per_S"])

    def test_exact_interaction(self):
        q = Fraction
        got = a.contrasts(q(1, 10), q(2, 10), q(3, 10), q(4, 10))
        self.assertEqual(got, dict(D_common=q(-1, 5), D_natural=q(-1, 5), O=q(1, 10), interaction=0))
        self.assertIsNone(a.contrasts(1, None, 0, 2)["interaction"])

    def test_ownership_and_midpoints(self):
        manifest, runs, estimates = {}, {}, {}
        for seed in range(3):
            for method in a.METHODS:
                change = method == "natural" and seed != 0
                uid = f"{seed}-{int(change)}"
                k = seed, 100, "mild", method
                manifest[k] = dict(run_id=uid, changed_bids=int(change), changed_asks=0)
                runs[uid,] = dict(mid_hash=uid if seed == 2 else "same")
                estimates[k] = dict.fromkeys((*a.PRIMARY, "X", "follower_attempts"), int(change))
        tables = defaultdict(list)
        a.ownership(tables, manifest, runs, estimates, 100, "mild", range(3))
        row, = tables["ownership"]
        self.assertEqual((row["n"], row["changed"], row["mid_changed"]), (3, 2, 1))
        self.assertEqual([r["O_X"] for r in tables["changed"]], [1, 1])
        manifest[1, 100, "mild", "natural"]["run_id"] = "1-0"
        with self.assertRaisesRegex(ValueError, "Changed opening"):
            a.ownership(tables, manifest, runs, estimates, 100, "mild", range(3))

    def test_degree_incidence(self):
        group = dict(owners=10, active=2, ever=0, attempts=4, no_depth=2, financial=0,
                     financial_suppressed=0, suppressed=2, sends=0, t_low_either1=0, t_low_either5=72000)
        second = dict(group, financial=1, ever=1)
        totals = [dict(attempts=16, financial=i) for i in [0, 2]]
        row = a.degree([group, second], totals)
        self.assertEqual((row["n_financial_share"], row["undefined"], row["above"]), (1, 1, 1))
        self.assertEqual((row["per_attempt"], row["per_eligible"]), (.125, .25))
        self.assertEqual((row["attempt_share"], row["financial_share"], row["excess"]), (.25, .5, .25))
        self.assertEqual((row["participation"], row["low_either5"]), (.2, .1))
        self.assertIsNone(a.degree([group], totals[:1])["financial_share"])

    def test_market_and_wealth(self):
        r = dict(slots=72000, two_sided=0, longest_gap=72000, spread_cents_sum=0,
                 best_bid_depth_sum=0, best_ask_depth_sum=0, bid_depth_sum=0, ask_depth_sum=0,
                 empty=72000, bid_only=0, ask_only=0, X=0, ever=0, repeat=0, first_bind=None,
                 **dict.fromkeys(a.LOW, None))
        stats = a.market([r])
        self.assertEqual(stats["coverage"], 0)
        for k in ("spread_cents", "first_bind", "low_either5"):
            self.assertIsNone(stats[k])
        checkpoint = a.resource(dict(free_cash=750, reserved_cash=250, free_shares=4,
                                     reserved_shares=1, wealth_ss=4000))
        self.assertEqual(checkpoint["wealth_sd_cents"], 2)
        self.assertEqual(checkpoint["reserved_cash_fraction"], Fraction(1, 4))

    def test_signs_and_matching(self):
        tables = defaultdict(list)
        estimates = {}
        # The second V=100-only seed must never enter a matched V comparison.
        for seed, v, g, t in [(73, 100, 40, 20), (73, 0, 10, 2), (19, 100, 200, 400)]:
            for regime, x in [("generous", g), ("intermediate", t)]:
                for method in a.METHODS:
                    estimates[seed, v, regime, method] = dict(X=x, source_X=2, follower_X=x-2,
                                                              follower_attempts=x)
        a.compare(tables, estimates, 0, "intermediate", [73], None)
        means = {r["comparison"]: r["mean"] for r in tables["pairs"] if r["outcome"] == "X"}
        self.assertEqual(means, dict(D_common=-8, D_natural=-8, O=0, interaction=0,
                                     V_common=-18, V_natural=-18, V_D_common=12))
        self.assertEqual(tables["signs"][0]["both"], 1)
        estimates[73, 0, "intermediate", "natural"]["source_X"] += 1
        with self.assertRaisesRegex(ValueError, "Traded-unit"):
            a.compare(tables, estimates, 0, "intermediate", [73], None)

    def test_key_coverage(self):
        with TemporaryDirectory() as tmp:
            p = Path(tmp)
            row = dict(seed=1, volume=100, regime="extreme", method="common")
            a.write(p, "manifest", [row])
            with self.assertRaisesRegex(ValueError, "coverage"):
                a.build(p, p/"summaries")
            a.write(p, "manifest", [row, row])
            with self.assertRaisesRegex(ValueError, "duplicate"):
                a.build(p, p/"summaries")


if __name__ == "__main__":
    unittest.main()
