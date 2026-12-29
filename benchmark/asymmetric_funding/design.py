"""Fixed IIc design. Task IDs describe physical runs, not statistical weights."""
import hashlib
from pathlib import Path
import tomllib

HERE = Path(__file__).resolve().parent
SPEC = tomllib.loads((HERE/"study.toml").read_text())
INPUTS = tomllib.loads((HERE.parent/"funding_dynamics/pilot.toml").read_text())["inputs"]
PERIOD = SPEC["period"]
STEPS = tuple(SPEC["horizons"])
ARMS = list(map(tuple, SPEC["arms"]))
LONG = ARMS[:SPEC["long_arms"]]
VALIDATION = SPEC["validation"]


def priority(i):
    return hashlib.sha256(f"LOBABM-1.4e-IIb-v1|{i}".encode("ascii")).digest(), i


SEEDS = sorted(range(1001,100001), key=priority)[:SPEC["short_ranks"]]
payload = "".join(f"{i}\n" for i in SEEDS).encode("ascii")
if (payload != (HERE/"seeds.txt").read_bytes() or
        payload != (HERE.parent/"paired_funding/seeds.txt").read_bytes() or
        hashlib.sha256(payload).hexdigest() != SPEC["seeds_sha256"] or
        (SEEDS[0],SEEDS[24],SEEDS[-1]) != (20813,7557,41805)):
    raise ValueError("Wrong IIb sample")
DIGEST = hashlib.sha256((HERE/"study.toml").read_bytes()+payload+Path(__file__).read_bytes()).hexdigest()


def task_id(seed, arm, horizon, mode):
    return f"{seed}-{arm[0]}-{arm[1]}-{horizon}-{mode}"


def extended(seed, arm):
    return seed in SEEDS[:SPEC["long_ranks"]] and arm in LONG


def tasks():
    for arm in ARMS:
        if arm[0] == arm[1]:
            yield task_id(17, arm, STEPS[0], "pilot")
    for seed in SEEDS:
        for arm in ARMS:
            yield task_id(seed, arm, STEPS[0], "short")
        for arm in LONG:
            if extended(seed, arm):
                yield task_id(seed, arm, STEPS[-1], "long")
        if seed == SEEDS[0]:
            for arm in reversed(ARMS):
                yield task_id(seed, arm, STEPS[0], "repeat")
            for arm in VALIDATION["intermediate_arms"]:
                for t in STEPS[1:-1]:
                    yield task_id(seed, arm, t, "check")


TASKS = list(tasks())
if len(TASKS) != len(set(TASKS)) or len(TASKS) != 1243:
    raise ValueError("Wrong validation design")
if __name__ == "__main__":
    print(DIGEST, len(TASKS), "physical jobs")
