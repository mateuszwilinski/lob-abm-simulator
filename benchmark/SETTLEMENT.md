# Exchange funding and settlement

By default each NetTrader starts with its full configured cash and shares. The exchange
reserves opening commitments from that owner's free balances and checks every
submission. The default simple and classification populations remain unrestricted. See the
[direct example](../examples/direct_settlement.jl) and the
[generated opening policy](../README.md#generated-openings).

The D, FIFO and Z audits assume individual network accounts. For
unrestricted networks use [the controlled example](../examples/unrestricted_network.jl).
The [funded heterogeneous example](../examples/funded_setup.jl) exercises
direct settlement. The [scheduled example](../examples/scheduled_funding.toml)
uses both policies and all five heterogeneous strategies. The economic digest skips absent
budgets so the new optional field has the same representation as an
unrestricted owner in 1.4c. Exact balances are checked separately.

## Current checks

Use Julia 1.12.4, the committed manifest and fresh directories outside
the checkout. Run one process at a time. For a desktop run monitor memory
pressure, swap and RSS. Stop D or FIFO above 1.5 GiB or 90 s and the other
jobs above 2.5 GiB or 300 s. Run D's short pilot before the standard cases.
These limits require external monitoring.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
work=$(mktemp -d)
julia --startup-file=no --project=. examples/direct_settlement.jl
julia --startup-file=no --project=. benchmark/settlement_study.jl D "$work/pilot" pilot
for case in D FIFO Z F; do
  julia --startup-file=no --project=. --heap-size-hint=420M benchmark/settlement_study.jl "$case" "$work/$case"
done
cmp "$work/D/sources.csv" "$work/FIFO/sources.csv"
cmp "$work/D/sources.csv" "$work/Z/sources.csv"
for case in D Z; do
  julia --startup-file=no --project=. --heap-size-hint=420M benchmark/settlement_replay.jl "$case" "$work/replay-$case"
done
julia --startup-file=no --project=. --heap-size-hint=420M benchmark/settlement_replay.jl D "$work/profile" profile
julia --startup-file=no --project=. benchmark/settlement_micro.jl "$work/ops"
```

For the short heterogeneous example and strict replay, follow the
[funding instructions](../README.md#funding-and-passive-settlement). Each
maker refresh contains several sequential proposals. Each taker plan can
leave children in the future queue. Count the activated children separately
from plans. A zero-fill submission can still be accepted. A suppressed
proposal has no event. Count it using the strategy demand and ID allocation,
never from a zero remainder. Check pending receipts between actions and
reconcile funded owners with signed flows across unrestricted counterparties.
A change of funding can change activity even with paired clocks and marks.

### Workloads and reconciliation

D and FIFO use the same ordered scale-free graph and differ only in tie
policy. Z uses Ae's empty graph with an explicit zero tick. All three have
1,000 default NetTraders and a 72,000-unit horizon (4,000 for the pilot).
F checks unrestricted classification without a financial ledger. All use
seed 17, events on and snapshots off. Keep the resolved configuration,
ordered network file where applicable, scheduler and stream metadata.

The study compares ordinary, capture-only and fully observed trajectories,
including remaining work. It checks generator continuations between the two
passes that capture streams. Common readers, proposal reconstruction and
hashing functions still come from earlier benchmark modules. The study
checks distinct budgets and bound accounts. Its independent network
[audit](settlement_checks.jl) uses exact rational values from integer cents
on D and FIFO or stored binary values on Z.

- `settlement.csv` checks all owners at opening, every 2,000 decisions and
  at termination. At each checkpoint the audit scans the live orders,
  verifies reservations and checks cash and shares against the original
  **individual endowment times population**. Between checkpoints it checks
  all touched owners after each activation, including pending receipts
  before their priority-zero replies. `activity.toml` gives counts and peaks.
- `holders.csv` records each owner's opening and terminal free, reserved
  and pending holdings and the trade flows from execution rows. Cash equals
  the initial endowment minus paid plus received. Shares equal the initial
  inventory plus bought minus sold. Sum all three components of each asset.
- `sizes.csv` counts requests by origin, side, type, outcome and quantities.
  Multiply by `count` when summing. The oracle checks the submitting owner's
  free resources against ordered FIFO lots. Reconstruct the submitted size
  from preceding linked fills plus the submission remainder. A suppressed
  request has no submission row. Depth and funding constraints can overlap.
  `trace.csv` samples the first request in each observed combination of
  source or follower, side, market or limit and full, reduced or zero.
- `sources.csv` compares source clocks and marks by trader, action and
  occurrence. Followers, cancellation targets and tie draws can differ.
  The observed pass collects temporary rational values and runs an explicit
  GC every 10,000 decisions. Use ordinary runs to time simulations.

For opening allocation tests see [opening.jl](../test/accounting/opening.jl).
The `:seed` observer sees sampled ownership before allocation. For final
assignments read the live orders by ID immediately after setup. An unfunded
manual owner fails setup. Generated network orders may move whole to a
different constrained trader after all affordable originals are protected.

### Counting passive updates and claims

Every fill issues one priority-zero update for the resting owner. It creates
a financial claim only when that owner has an account. Check the recipient
on the resting order before the fill. A partial fill creates its own reply,
as does a self-fill. The two chartist groups in the scheduled example have
different funding, so classifying by strategy name alone gives a wrong total.

Count updates issued, updates delivered, funded claims created and funded
claims settled independently. At each completed activation, the difference
between claims created and settled must equal `pending_credits(book)`.
Check each pending amount against its original message and the corresponding
owner's pending asset. An unrestricted notification has no financial effect.
The ordered update digest covers **all** replies. Zero pending claims at the
horizon says nothing about how many claims were settled.

For a reproducible check, run the [mixed example](../examples/scheduled_funding.toml)
with the [documented commands](../README.md#funding-and-passive-settlement).
With the supplied seed and settings it produces 295 executions. Of the 295
passive notifications, 255 settle funded claims and 40 go to unrestricted
owners. Reconstruct the passive group from the type-4 row's `agent_id` and
the ordered ID ranges in `groups.toml`. Read the corresponding group's
funding in `config.toml`. Verify delivered amounts during simulation.
An event file alone does not establish delivery.

For comparisons of accounting cost, verify identical accepted quantities,
event order, final inventory of orders and future queue first. In particular,
a funded market buy needs priced ask depth even with ample cash. Keep
one-time setup and CSV export separate from simulation. Pair warmed runs
on fresh books and report each simulation's time including garbage collection.

### Measuring exchange work

For fixed-flow replay both arms restore the same final opening assignments
in original order. One sizes the original requests from scratch.
The control uses unrestricted NoiseTrader order maps, skips zero submissions
and passes the already accepted quantities. Both consume real replies in
order. A separate untimed validation checks events, size decisions, passive
notifications, FIFO, ownership and all constrained terminal balances.
Exclude pair 0 in both blocks. The twelve measured pairs exclude capture,
scheduling, strategy draws, reset, checking and I/O. Report integrated minus
control time and bytes per original attempt, including suppressed attempts.
The time difference divided by unrestricted exchange time gives the relative
cost of funding and settlement for that fixed flow. Comparing ordinary runs
against pooled 1.4b-II also changes aggregate wealth and trading activity.

The microbenchmark checks each operation outside the timer. Rep 0 is warm-up
in each block. Each batch uses 64 fresh fixtures or 1,000 cycles of posting,
self-filling, settling and cancelling. The promoted case starts with a wide
binary balance. Reachable memory roots can overlap. See the script header
for the exact batch and validation boundaries.

## Archived controls

Use the **recorded revision** for old network replays. The current driver's
strict replay requires the `individual-funded-openings-v1` metadata marker.
Using a historical configuration with `--config` starts a new experiment
with current funding rules.

To reproduce the **1.4b-II** pooled account and extra opening wealth,
extract the following revision from a checkout containing its Git history.
Use the same safeguards and environment as above and a fresh output root.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
archive_out=$(mktemp -d)
ref=$(mktemp -d)
git archive d4490b80f62c4459d8a84518d78695d9c64c68d1 | tar -xf - -C "$ref"
(
  cd "$ref"
  julia --startup-file=no --project=. benchmark/settlement_study.jl D "$archive_out/pilot" pilot
  for case in D FIFO Z F; do
    julia --startup-file=no --project=. benchmark/settlement_study.jl "$case" "$archive_out/$case"
  done
)
```

For **1.4b-I** and the earlier floating-point behaviour, run the archived
[BUDGET](BUDGET.md), [BUDGET_PROBES](BUDGET_PROBES.md) and [FUNDING](FUNDING.md)
commands from the extraction below. In particular `opening_budget.jl`
assumes a pooled group and sampled owners without reassignment. These
historical entry points depend on helpers removed from the live path.

```sh
ref=$(mktemp -d)
archive_out=$(mktemp -d)
git archive 2b45c1a82af8e0c10bbbf82d56d2a4fb645c0b90 | tar -xf - -C "$ref"
(
  cd "$ref"
  julia --startup-file=no --project=. benchmark/budget_study.jl D random "$archive_out/pilot" pilot
  julia --startup-file=no --project=. benchmark/opening_budget.jl "$archive_out/pilot/network_D.csv" "$archive_out/opening"
)
```
