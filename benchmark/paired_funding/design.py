"""Predeclared sampling frame. Selection must never read a simulated result."""
import hashlib
from pathlib import Path
import tomllib

HERE = Path(__file__).resolve().parent
SPEC = tomllib.loads((HERE / "study.toml").read_text())
PILOT = tomllib.loads((HERE.parent / "funding_dynamics/pilot.toml").read_text())


def priority(seed):
    return hashlib.sha256(f"LOBABM-1.4e-IIb-v1|{seed}".encode("ascii")).digest(), seed


def sample():
    ordered = sorted(range(1001, 100001), key=priority)[:100]
    data = "".join(f"{seed}\n" for seed in ordered).encode("ascii")
    if ordered[:5] != [20813, 97684, 95103, 2493, 78318] or hashlib.sha256(data).hexdigest() != SPEC["seeds_sha256"]:
        raise ValueError("Invalid IIb sampling frame")
    return data


def blocks(seeds, volumes, counts):
    if len(set(seeds)) != len(seeds) or len(set(volumes)) != len(volumes):
        raise ValueError("Duplicate seed or opening size")
    return [(s, v) for v, n in zip(volumes, counts, strict=True) for s in seeds[:n]]


if __name__ == "__main__":
    with (HERE / "seeds.txt").open("xb") as f:
        f.write(sample())

payload = (HERE / "seeds.txt").read_bytes()
if payload != sample():
    raise ValueError("Unexpected seed order")
SEEDS = list(map(int, payload.splitlines()))
BLOCKS = blocks(SEEDS, SPEC["volumes"], SPEC["seed_counts"])
ARMS = SPEC["regimes"]
BUDGET = {a: SPEC["shares"].get(a) for a in ARMS}
if BUDGET != {x["name"]: x.get("B") for x in PILOT["regimes"]}:
    raise ValueError("IIa regimes changed")
DIGEST = hashlib.sha256((HERE / "study.toml").read_bytes() + payload + Path(__file__).read_bytes()).hexdigest()


def validation(seed, v):
    check = SPEC["validation"]
    rank = SEEDS.index(seed) + 1
    return rank in check["ordinary_all_volumes"] or (v == 100 and rank in check["ordinary_primary_only"])

