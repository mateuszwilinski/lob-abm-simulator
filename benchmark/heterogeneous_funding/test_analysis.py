"""Standard-library checks using artificial counts and the frozen strategy identities."""
import csv
from fractions import Fraction
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

if __package__:
    from . import analyze as a
else:
    import analyze as a


def group(family="Chartist", **fields):
    return dict(dict.fromkeys(a.COUNTS, 0), family=family, **fields)


def fixture(root):
    profiles, funding = a.populations()
    runs, groups = [], []
    for key in a.cases():
        design, seed, policy, rule, period = key
        run = "-".join(map(str, key[:-1]))
        stopped = (design == "F" and seed == 1 and policy == "individual" and
                   rule == "experimental" and period in {"r4", "full"})
        duration = {"prefix": 72000, "full": 720000, "r1": 179999, "r4": 180001}.get(period, 180000)
        duration = duration if design == "F" else 400
        r = dict(zip(a.KEY, key, strict=True))
        r.update(run=run, status="price-stopped" if stopped else "complete")
        runs.append(r)
        if stopped:
            continue
        r.update(slots=duration, two_sided=duration, empty=0, bid_only=0, ask_only=0)
        scale = 4 if design == "F" and period == "full" else 1
        for label, (family, size) in profiles[design].items():
            # Only one group trades. Keep every other owner for participation denominators.
            x = 0
            if label == "Chartist(1)":
                x = 10 + 3*(policy == "unrestricted") + (2 if seed != 2 else -1)*(rule == "experimental")
                x *= scale
            mode = funding[design, policy][label]
            groups.append(group(family, group=label, funding=mode, claims=x if mode == "individual" else 0,
                                notifications=x if mode == "unrestricted" else 0,
                                run=run, interval=period, owners=size, activations=2*x, limits=x,
                                attempts=x, full=x, submitted=x, positive=x, fills=x, Q=x, U=x, A=x, X=x))
    a.write(root, "groups", groups)
    a.write(root, "runs", runs)
    return runs, groups


def read(file):
    with file.open(newline="") as stream:
        return list(csv.DictReader(stream))


def one(rows, **fields):
    match, = [r for r in rows if all(r[k] == str(v) for k, v in fields.items())]
    return match


class Analysis(unittest.TestCase):
    def test_denominators(self):
        chart = group(owners=3, funding="individual", attempts=5, limits=4, markets=1, full=2, reduced=1,
                      suppressed=2, submitted=3, positive=1, Q=20, U=16, A=12, X=5, L=7, fills=2,
                      self_fills=1, financial=2, cash=1, inventory=1, financial_suppressed=1,
                      financial_reduced=1, no_depth=1, covered=1, failed_signals=1,
                      missing_mid_limits=2, both_missing=1, missing_lag_only=1, flips=1)
        a.check_group(chart)
        r = a.metrics([chart])
        self.assertEqual((r["financial_pct"], r["financial_eligible_pct"], r["covered_pct"]), (40, 50, 50))
        self.assertEqual((r["financial_Q_pct"], r["depth_Q_pct"], r["self_fill_pct"]), (20, 20, 50))
        self.assertEqual((r["zero_fill"], r["zero_fill_pct"]), (2, Fraction(200, 3)))
        self.assertEqual((r["failed_signal_pct"], r["flips_pct"]), (50, 25))
        other = group("NoiseTrader", owners=7, attempts=8, limits=6, markets=2)
        m = a.metrics([chart, other], dict(slots=10, two_sided=8, empty=1, bid_only=1, ask_only=0))
        self.assertEqual((m["chart_limits"], m["missing_mid_pct"], m["both_missing_pct"]), (4, 50, 25))
        self.assertEqual((m["failed_signal_pct"], m["coverage_pct"]), (50, 80))
        self.assertEqual(m["financial_pct"], Fraction(200, 13))
        with self.assertRaisesRegex(ValueError, "Chartist"):
            a.check_group(dict(chart, both_missing=3))
        with self.assertRaisesRegex(ValueError, "Executed"):
            a.check_group(dict(chart, X=6))

    def test_missing_and_signs(self):
        idle = a.metrics([group(owners=1)])
        self.assertEqual(idle["attempts_per_owner"], 0)
        for k in ("financial_pct", "zero_fill_pct", "missing_mid_pct", "X_per_attempt"):
            self.assertIsNone(idle[k])
        self.assertEqual(a.minus({"x": None}, {"x": 4}), {"x": None})
        s = a.statistics([-2, 0, None, 2, 8])
        self.assertEqual([s[k] for k in ("valid", "mean", "median", "min", "max")], [4, 2, 1, -2, 8])
        self.assertEqual([s[k] for k in ("positive", "zero", "negative")], [2, 1, 1])
        self.assertIsNone(a.statistics([None])["mean"])

    def test_grid(self):
        with TemporaryDirectory() as work:
            root = Path(work)
            runs, groups = fixture(root)
            a.build(root, root/"summary")
            levels, changes, summary = [read(root/"summary"/(k+".csv")) for k in ("levels", "changes", "summary")]
            self.assertEqual({r["design"] for r in summary}, {"F"})
            control = dict(design="s1", interval="full", policy="mixed", rule="existing", scope="group")
            for label, mode in (("Chartist(1)", "individual"), ("Chartist(2)", "unrestricted")):
                self.assertEqual(one(levels, group=label, **control)["funding"], mode)
            key = dict(design="F", scope="market", policy="individual", rule="experimental")
            diff = one(changes, **key, seed=17, interval="full", comparison="individual-unrestricted")
            self.assertEqual(diff["X"], "-12")
            diff = one(changes, **key, seed=1, interval="full", comparison="experimental-existing")
            self.assertEqual((diff["X"], diff["left_status"]), ("", "price-stopped"))
            key.update(kind="change", measure="X", comparison="experimental-existing")
            result = one(summary, **key, interval="full")
            self.assertEqual([result[k] for k in ("planned", "complete", "valid", "min", "max", "median",
                                                  "positive", "zero", "negative")],
                             ["8", "7", "7", "-4", "8", "8", "6", "0", "1"])
            self.assertAlmostEqual(float(result["mean"]), 44/7)
            self.assertEqual(one(summary, **key, interval="prefix")["valid"], "8")
            self.assertEqual(one(summary, **key, interval="r4")["valid"], "7")
            a.write(root, "groups", groups + [groups[0]])
            with self.assertRaisesRegex(ValueError, "duplicate group"):
                a.intervals(root)
            a.write(root, "groups", groups[:-1])
            with self.assertRaises(ValueError):
                a.intervals(root)
            a.write(root, "groups", groups)
            runs[-1]["empty"] += 1
            runs[-1]["two_sided"] -= 1
            a.write(root, "runs", runs)
            with self.assertRaisesRegex(ValueError, "Regime sum"):
                a.intervals(root)


if __name__ == "__main__":
    unittest.main()
