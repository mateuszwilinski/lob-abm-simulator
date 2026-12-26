# Exchange funding and settlement

The live exchange checks every NetTrader submission. Other trader types
remain unrestricted. See the [direct example](../examples/direct_settlement.jl).
The network builder still supplies a single budget per group. Opening bids
and asks add initial reserved cash and shares to each distinct account.
This temporary convention preserves free resources through 1.4b-II.
It does not establish feasibility against an individual endowment.

### Current checks

Use Julia 1.12.4, the committed manifest and fresh directories outside
the checkout. Run one process at a time. For a desktop run monitor memory
pressure, swap and RSS. Stop D or FIFO above 1.5 GiB or 90 s and the other
jobs above 2.5 GiB or 300 s. Run D's short pilot before the standard cases.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
work=$(mktemp -d)
julia --startup-file=no --project=. examples/direct_settlement.jl
julia --startup-file=no --project=. benchmark/settlement_study.jl D "$work/pilot" pilot
for case in D FIFO Z F; do
  julia --startup-file=no --project=. benchmark/settlement_study.jl "$case" "$work/$case"
done
for case in D Z; do
  julia --startup-file=no --project=. benchmark/settlement_replay.jl "$case" "$work/replay-$case"
done
julia --startup-file=no --project=. benchmark/settlement_replay.jl D "$work/profile" profile
julia --startup-file=no --project=. benchmark/settlement_micro.jl "$work/ops"
```

D and FIFO use the same ordered scale-free graph and differ in tie policy.
Z resolves the isolated events case with an explicit zero tick. F checks
unrestricted classification. The builder writes the effective configuration
and input checksums. The study compares ordinary, capture-only and observed
runs, including remaining work and generator continuations. It uses the
earlier benchmark modules for shared readers, input prediction and hashes.
The size oracle independently walks ordered lots using exact rationals.
D prices are integer cents and Z uses the stored binary values.
For the shared pool, total assets include amounts in transit. Each decision
starts after the previous passive updates. The audit reconstructs commitments
from the opening and events, checks wealth at every activation and periodically
scans all resting orders. An order's submitted quantity includes its fills.
A suppressed attempt has no submission row. Depth and funding constraints can
overlap. The compact trace focuses on the first changes found on the pinned
1.4b-I inputs, or an opening example in Z.

For the matched replay, both arms rebuild their opening and run through
the same final decisions. One sizes the original requests from scratch.
The control uses unrestricted NoiseTrader order maps, skips zero submissions
and passes the already accepted quantities. Both consume real replies in
order. A separate untimed validation checks events, size decisions, passive
notifications, FIFO, ownership and the integrated account. Twelve paired
passes exclude capture, scheduling, strategy draws, reset, checking and I/O.
Report gross cost per original attempt, including suppressed attempts.
Use ordinary runs to measure changes relative to the old floating-point
implementation. Profiles and diagnostic passes have additional overhead.

The microbenchmark checks each operation outside the timer. Rep 0 is warm-up
in each block. Each batch uses 64 fresh fixtures or 1,000 cycles of posting,
self-filling, settling and cancelling. The promoted case starts with a wide
binary balance. Reachable memory roots can overlap. See the script header
for the exact batch and validation boundaries.

### Archived controls

[BUDGET](BUDGET.md), [BUDGET_PROBES](BUDGET_PROBES.md) and
[FUNDING](FUNDING.md) describe historical helper behaviour. Run those
commands from this extraction, or the review package's equivalent base.zip.
Their historical entry points depend on methods removed from the live path.

```sh
ref=$(mktemp -d)
archive_out=$(mktemp -d)
git archive 2b45c1a82af8e0c10bbbf82d56d2a4fb645c0b90 | tar -xf - -C "$ref"
cd "$ref"
julia --startup-file=no --project=. benchmark/budget_study.jl D random "$archive_out/D"
```
