"""Small synthetic order, graph and configuration controls for the IIc opening audit."""
import csv
from hashlib import sha256
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

if __package__:
    from . import opening as o
else:
    import opening as o


def orders():
    """Both sides round to the same tick, and owner 1 cannot cover a third ask."""
    for i in range(1, 101):
        bid = i > 3
        price = 99.999 if bid else 100.001
        sampled = i if bid else 1
        owner = 2 if i == 3 else sampled
        row = dict(id=i, sampled=sampled, raw_hex=struct.pack(">d", price).hex(), bid=int(bid),
                   price_cents=9999 if bid else 10001, owner=owner, fifo=i-3 if bid else i,
                   rank=int(i == 3))
        yield {k: str(v) for k, v in row.items()}


def write(path, fields, rows):
    with path.open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def fixture(root):
    design = root/"design"
    design.mkdir()
    # Ring with four neighbors in either direction. Hash the exact ordered input.
    edges = [f"{i},{(i+j-1)%1000+1},0.0625\n" for i in o.OWNERS for j in range(1, 5)]
    (design/"network_D.csv").write_text("".join(edges))
    (design/"study.toml").write_text("fixture = true\n")
    (design/"template.toml").write_text(
        "end_time = 72000\nseed = 17\n[[groups]]\nmoney = 500000.0\nshares = 5000\n")
    inputs = {p.name: sha256(p.read_bytes()).hexdigest() for p in design.iterdir()}
    data = b"end_time = 72000\nseed = 88\n[[groups]]\nmoney = 5000.0\nshares = 150\n"
    (root/"config.toml").write_bytes(data)
    rows = list(orders())
    write(root/"orders.csv", o.ORDER, rows)
    registry, _ = o.graph((design/"network_D.csv").read_bytes())
    raw, ordered = sha256(), sha256()
    for r in rows:
        raw.update(struct.pack("<QQ", int(r["raw_hex"], 16), int(r["sampled"])))
        ordered.update(struct.pack("<5q", *(int(r[k]) for k in ("id", "owner", "price_cents", "bid")), 1))
    meta = dict(seed=88, BC=50, BS=150, horizon=72000, first_id=101, highest_id=100,
                order_hash=ordered.hexdigest(), raw_hash=raw.hexdigest(),
                registry_hash=o.registry_hash(registry, [int(r["owner"]) for r in rows]),
                graph_hash=inputs["network_D.csv"], config_hash=sha256(data).hexdigest(),
                fundamental_hash=sha256(struct.pack("<d", 100.0)*72000).hexdigest(),
                price_tail="a"*64, owner_tail="b"*64, agent_hash="c"*64, tie_hash="d"*64)
    write(root/"start.csv", o.START, [meta])
    return inputs, meta


class Opening(unittest.TestCase):
    def test_fifo_reassignment_and_reservations(self):
        rows = list(orders())
        degrees = dict.fromkeys(o.OWNERS, 8)
        _, _, holdings = o.reconstruct(rows, degrees, 50, 150)
        self.assertEqual(len(holdings), 1000)
        self.assertEqual([holdings[i] for i in (1, 2, 4, 1000)], [(0, 2), (0, 1), (9999, 0), (0, 0)])
        for bc, bs in [(50, 1), (0, 150)]:
            with self.assertRaisesRegex(ValueError, "target commitments"):
                o.reconstruct(rows, degrees, bc, bs)
        for i, patch_row in [(0, dict(price_cents="10000")), (3, dict(price_cents="10000")),
                             (2, dict(owner="1", rank="0")), (1, dict(fifo="1")),
                             (1, dict(rank="1")), (0, dict(raw_hex="0"))]:
            damaged = rows.copy()
            damaged[i] = dict(rows[i], **patch_row)
            with self.subTest(patch=patch_row, i=i), self.assertRaises(ValueError):
                o.reconstruct(damaged, degrees, 50, 150)

    def test_integrity(self):
        with TemporaryDirectory() as work:
            folder = Path(work)
            inputs, meta = fixture(folder)

            def verify(bc=50, bs=150, t=72000):
                return o.check(folder, 88, bc, bs, t, folder/"design")

            with patch.dict(o.INPUTS, inputs):
                record, holdings, degree = verify()
                self.assertEqual(record["order_hash"], meta["order_hash"])
                self.assertEqual((len(holdings), len(degree), set(degree.values())), (1000, 1000, {8}))
                degree[1] = -1
                self.assertEqual(verify()[2][1], 8)
                for args in [(150, 50), (50, 150, 288000)]:
                    with self.assertRaisesRegex(ValueError, "configuration"):
                        verify(*args)
                for field in ("order_hash", "raw_hash", "registry_hash", "fundamental_hash", "config_hash"):
                    write(folder/"start.csv", o.START, [dict(meta, **{field: "0"*64})])
                    with self.subTest(field=field), self.assertRaisesRegex(ValueError, field):
                        verify()
                write(folder/"start.csv", o.START, [meta])
                (folder/"design/network_D.csv").write_bytes(b"")
                with self.assertRaisesRegex(ValueError, "design digest"):
                    verify()


if __name__ == "__main__":
    unittest.main()
