"""Independent IIc reconstruction of the saved donor and its target commitments.

Julia checks draws against the seeded streams, actual recipient shuffles, live
handles and the restored calendar. This check uses the stored raw draws and
independently tests prices, FIFO, reassignment, registry and both resources.
"""
import csv
from functools import lru_cache
from hashlib import sha256
from pathlib import Path
import re
import struct
import sys

if __package__:
    from .design import ARMS, INPUTS, SPEC, STEPS
else:
    from design import ARMS, INPUTS, SPEC, STEPS

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from funding_dynamics import audit as pilot
from funding_dynamics.audit import OWNERS, require
from opening_study import audit as donor
from paired_funding.check_opening import dict_keys, registry_hash

START = ("seed BC BS horizon first_id highest_id order_hash raw_hash price_tail owner_tail "
         "registry_hash agent_hash tie_hash config_hash fundamental_hash graph_hash").split()
ORDER = "id sampled raw_hex bid price_cents owner fifo rank".split()
V = SPEC["initial_volume"]


def read(path, columns, count):
    records = list(donor.rows(path))
    require(len(records) == count and list(records[0]) == columns, "opening schema", path)
    return records


@lru_cache(maxsize=1)
def graph(data):
    """The cache key is the full verified file, including its edge order."""
    neighbors = {i: [] for i in dict_keys(OWNERS)}
    for left, right, value in csv.reader(data.decode("ascii").splitlines()):
        i, j, weight = int(left), int(right), float(value)
        require(i in neighbors and j in neighbors and i != j and weight == .0625, "graph edge")
        neighbors[i].append((j, weight))
        neighbors[j].append((i, weight))
    degrees = {i: len(adjacent) for i, adjacent in neighbors.items()}
    require(sum(degrees.values()) == 8000 and min(degrees.values()) >= 4, "graph degrees")
    registry = {i: struct.pack("<qq", i, degrees[i]) +
                b"".join(struct.pack("<qd", j, w) for j, w in adjacent)
                for i, adjacent in neighbors.items()}
    return registry, degrees


def inputs(design_dir):
    data = {}
    for name, digest in INPUTS.items():
        data[name] = (design_dir/name).read_bytes()
        require(sha256(data[name]).hexdigest() == digest, "design digest", name)
    return data["template.toml"], *graph(data["network_D.csv"])


def config(template, seed, bc, bs, horizon):
    """Canonical sorted Julia TOML with exactly four varying values."""
    require((bc, bs) in ARMS and horizon in STEPS and seed > 0, "opening key")
    updates = dict(seed=seed, end_time=horizon, money=100.0*bc, shares=bs)
    for key, value in updates.items():
        template, n = re.subn(rb"^" + key.encode() + rb" = [0-9.]+$",
                              f"{key} = {value}".encode(), template, flags=re.MULTILINE)
        require(n == 1, "template key", key)
    return template


@lru_cache(maxsize=len(STEPS))
def fundamental_hash(horizon):
    require(horizon in STEPS, "horizon")
    return sha256(struct.pack("<d", 100.0)*horizon).hexdigest()


def reconstruct(orders, degrees, bc, bs):
    for row in orders:
        require(re.fullmatch("[0-9a-f]{16}", row["raw_hex"]) and int(row["price_cents"]) > 0,
                "opening tick or raw bits")
    # Symbol and one-share size are constant in the pinned template. The
    # symmetric check applies solely to the B=2 donor. Price repair and
    # transfer eligibility precede independent target reservation checks.
    enriched = [dict(r, symbol="ABC", quantity="1") for r in orders]
    state, raw = pilot.opening_state(enriched, V, 2, 2, degrees)
    require(state.max_c <= 10000*bc and state.max_s <= bs, "target commitments")
    commitments = {i: (state.cash[i-1], state.shares[i-1]) for i in OWNERS}
    return state.fields["actual"], raw, commitments


def check(folder, seed, bc, bs, horizon, design_dir):
    template, registry, degrees = inputs(design_dir)
    expected = config(template, seed, bc, bs, horizon)
    require((folder/"config.toml").read_bytes() == expected, "effective configuration")
    meta, = read(folder/"start.csv", START, 1)
    orders = read(folder/"orders.csv", ORDER, V)
    for key in ("price_tail", "owner_tail", "agent_hash", "tie_hash"):
        require(re.fullmatch("[0-9a-f]{64}", meta[key]), "continuation hash", key)
    order_hash, raw, commitments = reconstruct(orders, degrees, bc, bs)
    if (seed, V) in pilot.REFERENCE:
        require(order_hash == pilot.REFERENCE[seed, V], "IIa donor fingerprint")
    donor.check(meta, seed=seed, BC=bc, BS=bs, horizon=horizon, highest_id=V, first_id=V+1,
                order_hash=order_hash, raw_hash=raw, graph_hash=INPUTS["network_D.csv"],
                config_hash=sha256(expected).hexdigest(), fundamental_hash=fundamental_hash(horizon),
                registry_hash=registry_hash(registry, [int(r["owner"]) for r in orders]))
    return meta, commitments, degrees.copy()
