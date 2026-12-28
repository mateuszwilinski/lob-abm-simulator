"""Reconstruct one IIb manifest block from its ordered graph, configs and order records.

Julia replay checks the actual streams, permutations, account bindings and live handles.
The batch verifier pins the source fingerprint and compares raw prefixes between volumes.
"""
import csv
import re
import struct
import sys
import tomllib
from collections import defaultdict
from hashlib import sha256
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from funding_dynamics import audit as pilot
from funding_dynamics.audit import require
from opening_study import audit as opening
from paired_funding.design import ARMS, BUDGET, PILOT, SPEC

IDENTITY = ("seed volume regime B order_hash accounts_hash raw_hash price_tail owner_tail "
            "config_hash fundamental_hash registry_hash agent_hash tie_hash content_hash").split()
CONTINUATIONS = "price_tail owner_tail agent_hash tie_hash content_hash".split()
FUNDAMENTAL = sha256(struct.pack("<d", 100.0) * SPEC["horizon"]).hexdigest()


def scheduler_hash(seed):
    # Canonical sorted TOML emitted by the activation-v1 default scheduler.
    text = f'''derivation = "xor-0x5343484544554c45-v1"
explicit = false
generator = "Random.Xoshiro"
tie_break = "random"
tie_seed = {seed ^ 0x5343484544554c45}
version = "activation-v1"

[agent_priority]
Chartist = 0
Fundamentalist = 0
MarketMaker = 0
MarketTaker = 0
NetTrader = 0
NoiseTrader = 0
'''
    return sha256(text.encode("ascii")).hexdigest()


def dict_keys(ids):
    """Julia 1.12.4 Base Dict with positive, distinct Int64 insertions and no deletions."""
    if len(ids) < 2:
        return ids
    mask = (1 << 64) - 1
    slots = [0] * 16

    def insert(k, limit=None):
        # Base.hash_64_64, then linear probing from the low bits.
        n = (~k + (k << 21)) & mask
        n = ((n ^ (n >> 24)) * 265) & mask
        n = ((n ^ (n >> 14)) * 21) & mask
        i = ((n ^ (n >> 28)) * (1 + (1 << 31))) % len(slots)
        collisions = 0
        while slots[i]:
            i = (i + 1) % len(slots)
            collisions += 1
            if collisions == limit:
                return False
        slots[i] = k
        return True

    def grow(size):
        nonlocal slots
        previous, slots = slots, [0] * size
        for existing in filter(None, previous):
            insert(existing)

    for count, key in enumerate(ids, 1):
        while not insert(key, max(16, len(slots) >> 6)):
            grow(4 * len(slots))
        if count * 3 > len(slots) * 2:
            grow(1 << (4 * count - 1).bit_length())
    return list(filter(None, slots))


def registry(root, folder, degrees):
    graph = defaultdict(list)
    with (root / "design/network_D.csv").open(newline="") as f:
        for i, j, weight in csv.reader(f):
            graph[int(i)].append((int(j), float(weight)))
            graph[int(j)].append((int(i), float(weight)))
    result = {}
    for pos, (r, i) in enumerate(zip(opening.rows(folder / "registry.csv"),
                                    dict_keys(pilot.OWNERS), strict=True), 1):
        opening.check(r, position=pos, id=i, degree=degrees[i])
        result[i] = struct.pack("<qq", i, degrees[i]) + b"".join(
            struct.pack("<qd", j, w) for j, w in graph[i])
    return result


def registry_hash(graph, owners):
    orders = defaultdict(list)
    for i, owner in enumerate(owners, 1):
        orders[owner].append(i)
    h = sha256()
    for owner, prefix in graph.items():
        ids = dict_keys(orders[owner])
        h.update(prefix)
        h.update(struct.pack(f"<{1+len(ids)}q", len(ids), *ids))
    return h.hexdigest()


def changes(bids, before, after):
    counts = [0, 0]
    people = [set(), set()]
    for bid, old, new in zip(bids, before, after, strict=True):
        if old != new:
            counts[bid] += 1
            people[bid].update((old, new))
    return counts[1], counts[0], len(people[1]), len(people[0]), len(people[0] | people[1])


def check(root: Path, folder: Path, s: int, v: int):
    """Return the validated logical-key index for the requested seed and volume."""
    require(v in SPEC["volumes"], "opening volume", v)
    for file, expected in PILOT["inputs"].items():
        require(pilot.hashed(root / "design" / file) == expected, "design digest", file)
    opening.design(root)
    template = tomllib.loads((root / "design/template.toml").read_text())
    degrees = opening.degrees(root)
    graph = registry(root, folder, degrees)
    keys = [(s, v, g, m) for g in ARMS for m in SPEC["methods"]]
    starts = pilot.keyed(opening.rows(folder / "starts.csv"), pilot.key, keys, "starts")
    orders = {key: [] for key in keys}
    for r in opening.rows(folder / "orders.csv"):
        key = pilot.key(r)
        require(key in orders, "unexpected opening order", key)
        orders[key].append(r)

    donor = orders[s, v, SPEC["donor"], "natural"]
    pilot.opening_state(donor, v, BUDGET[SPEC["donor"]], BUDGET[SPEC["donor"]], degrees)
    common = [int(o["owner"]) for o in donor]
    sampled = [int(o["sampled"]) for o in donor]
    bids = [int(o["bid"]) for o in donor]
    book = [(int(o["id"]), int(o["sampled"]), int(o["price_cents"]), int(o["bid"])) for o in donor]
    baseline = opening.Holdings(book, {})
    market = sha256(b"".join(struct.pack("<4q", i, p, bid, 1) for i, _, p, bid in book)).hexdigest()
    prefix = sha256(b"".join(struct.pack("<QQ", int(o["raw_hex"], 16), int(o["sampled"]))
                              for o in donor[:100])).hexdigest() if v else None
    streams = set()
    registries = {}
    for key, start in starts.items():
        _, _, g, m = key
        b = BUDGET[g]
        cfg = folder / "configs" / f"{s}-{v}-{g}.toml"
        pilot.config(tomllib.loads(cfg.read_text()), template, s, v, g)
        rows = orders[key]
        funding = BUDGET[SPEC["donor"]] if m == "common" else b
        state, raw = pilot.opening_state(rows, v, b, funding, degrees)
        owners = [int(o["owner"]) for o in rows]
        ranks = [int(o["rank"]) for o in rows]
        same = owners == common
        for o, d in zip(rows, donor, strict=True):
            opening.check(o, sampled=d["sampled"], raw_hex=d["raw_hex"], bid=d["bid"],
                          price_cents=d["price_cents"])
            if m == "common" or same:
                opening.check(o, owner=d["owner"], rank=d["rank"])

        reuse = m == "natural" and same
        reference = starts[s, v, g, "common"]
        require(same == (reference["identity"] == start["identity"]), "reuse proof", key)
        require(same or (v and g != SPEC["donor"]), "mandatory reuse", key)
        path = "common" if reuse else m
        require(start["identity"] == pilot.joined([start[f] for f in IDENTITY]), "identity", key)
        require(all(re.fullmatch("[0-9a-f]{64}", start[k]) for k in CONTINUATIONS), "stream hash", key)
        streams.add(tuple(start[k] for k in CONTINUATIONS))
        order_hash = state.fields["actual"]
        if order_hash not in registries:
            registries[order_hash] = registry_hash(graph, owners)

        nb, na, ob, oa, total = changes(bids, common, owners)
        sb, sa, ub, ua, touched = changes(bids, sampled, owners)
        opening.check(start, seed=s, volume=v, B=b, run_id=f"{s}-{v}-{g}-{path}", reused=int(reuse),
                      order_hash=order_hash, accounts_hash=opening.account_hash(state, b), raw_hash=raw,
                      config_hash=pilot.hashed(cfg), fundamental_hash=FUNDAMENTAL, registry_hash=registries[order_hash],
                      sampled_changes=sb+sa, bid_cents=state.total_c, ask_units=state.total_s,
                      committed_owners=state.fields["owners"], changed_bids=nb, changed_asks=na,
                      changed_bid_owners=ob, changed_ask_owners=oa, changed_owners=total,
                      sampled_bid_changes=sb, sampled_ask_changes=sa, sampled_bid_owners=ub,
                      sampled_ask_owners=ua, sampled_owners=touched, min_cash_B=baseline.cash_B,
                      min_share_B=baseline.max_s, min_B=baseline.B_min, market_hash=market,
                      owners_hash=sha256(struct.pack(f"<{v}q", *owners)).hexdigest(),
                      rank_hash=sha256(struct.pack(f"<{v}q", *ranks)).hexdigest(),
                      graph_hash=pilot.D_GRAPH, raw_prefix_0=sha256().hexdigest(), raw_prefix_100=prefix,
                      highest_id=v, first_id=v+1, scheduler_hash=scheduler_hash(s),
                      commitment_hash=sha256(b"".join(struct.pack("<qq", c, q)
                                               for c, q in zip(state.cash, state.shares))).hexdigest())
    require(len(streams) == 1, "inconsistent initial streams or content", s, v)
    return starts
