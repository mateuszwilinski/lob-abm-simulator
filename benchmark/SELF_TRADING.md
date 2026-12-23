# Self-trading on the desktop workloads

Run one [desktop case](README.md#controlled-measurements-and-scaling) per
process from the repository root with Julia 1.12.4. The destination must be
new. Append `pilot` to select the shorter smoke horizon.

```sh
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
out=$(mktemp -d)
julia --startup-file=no --project=. benchmark/self_trading.jl B "$out/pilot" pilot
julia --startup-file=no --project=. benchmark/self_trading.jl B "$out/B"
```

The cases are A, Ae, B, C, D, E, E10 and F. Use simulation seed 17 and graph
seed 1 as defined in the workload builder. To require the original graph bytes
set `LOB_REFERENCE` to the directory containing `A/network_A.csv` through
`D/network_D.csv`. Ae checks A's empty graph. Monitor memory pressure, swap,
time and RSS externally. Pilot D separately with a limit of 90 seconds and
1.5 GiB per process. Other cases use 300 seconds and 2.5 GiB. Stop and retain
partial evidence on excessive resource use or sustained swapping.

The output contains the resolved `config.toml`, the ordered network input
where applicable, initial quotes and lock/cross flags in `initial.csv`, and
the original simulation CSVs under `streams/`. Verify stream sizes and SHA-256
against the reviewed references before discarding temporary streams. Compare A
and Ae mid-prices, and compare E and E10 mid-prices, events and self-trading
tables excluding the case label. Keep these duplicate trajectories separate.
The measurements describe one seed and do not estimate population rates.

## Tables

`cases.csv`, `families.csv` and `groups.csv` report the same measures. Each
type-4 row contributes one fill and its executed size once. The passive
`agent_id` and aggressive `cross_agent` must match for a self fill. Both
order IDs must be distinct, positive and traceable to their owners via seeded
orders or submissions. The analysis assigns each fill to the **aggressor's**
configured ID range and checks that family and group totals each sum to the
case totals. Shared budgets and the scheduler's `self_orders` counter play
no part in this definition.

- `self_fill_pct` and `self_unit_pct` give the percentage of that row's
  fills and executed units due to self-trading.
- `share_self_fills_pct` and `share_self_units_pct` give that row's
  contribution to the whole case's self fills and self-executed units.
- `aggressive_orders` counts distinct `cross_order` IDs with fills. The
  `any_self` subset is split into `only_self` and `mixed` (both self and
  external fills). `any_self_pct` uses aggressive orders with fills as its
  denominator.

Percentages with zero denominator are `unavailable`. Case A records only
mid-prices, so all self-trading metrics are unavailable. Use Ae for the
isolated-trader measurements.
