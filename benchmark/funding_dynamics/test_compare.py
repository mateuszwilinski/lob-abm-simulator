"""Balance landmarks on small decision tapes, without running Julia."""
import unittest

import compare


def decision(cash, shares, time=1):
    row = compare.Decision._make([0] * len(compare.Decision._fields))
    return row._replace(time=time, owner=7, kind=2, buy=1, cash=cash, shares=shares)


def inspect(left, right):
    def tape(rows):
        return b"".join(compare.PACK.pack(*row) for row in rows)

    key = ("policy", "17", "100", "unrestricted", "left", "right", "", "")
    row, windows = compare.inspect(key, {}, tape(left), tape(right))
    return dict(zip(compare.COLUMNS, row, strict=True)), windows


class BalanceTests(unittest.TestCase):
    def test_missing_balances_preserve_first_real_decision(self):
        funded = decision(50000, 5)
        absent = decision(-1, -1)
        row, windows = inspect(
            [funded, funded._replace(time=2), funded._replace(time=3, Q=1)],
            [absent, absent._replace(time=2), absent._replace(time=3, Q=1, U=1, A=1, E=1)],
        )
        self.assertEqual((row["decision"], row["cause"]), (3, "market_buy_depth_policy"))
        for field in ("balance_decision", "balance_time", "balance_owner"):
            self.assertEqual(row[field], "")
        self.assertEqual([w[5] for w in windows], [2, 3, 2, 3])

    def test_unavailable_component_on_either_side(self):
        for missing in (decision(-1, 0), decision(0, -1), decision(-1, -1)):
            for a, b in ((missing, decision(0, 0)), (decision(0, 0), missing)):
                row, windows = inspect([a], [b])
                self.assertEqual(row["balance_decision"], "")
                self.assertEqual(windows, [])

    def test_zero_is_a_recorded_balance(self):
        for positive in (decision(1, 0, 8), decision(0, 1, 8)):
            zero = decision(0, 0)
            row, _ = inspect([zero, zero._replace(time=8)], [zero, positive])
            self.assertEqual((row["balance_decision"], row["balance_time"], row["balance_owner"]),
                             (2, 8, 7))
            self.assertEqual(row["cause"], "equal")


if __name__ == "__main__":
    unittest.main()
