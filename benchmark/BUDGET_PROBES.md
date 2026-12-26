# Small funding probes

> **Archive.** Run the commands on this page in a clean extraction of
> `2b45c1a82af8e0c10bbbf82d56d2a4fb645c0b90` (1.4b-I). They use the
> historical Float64 funding path. The current exchange uses exact accounts.
> See [settlement checks and extraction instructions](SETTLEMENT.md).

Run from the repository root on Julia 1.12.4 with the pinned manifest.
The argument must name a new directory. No graph files are needed.

```sh
work=$(mktemp -d)
julia --startup-file=no --project=. benchmark/probe_budget.jl "$work/probes"
```

These disposable fixtures characterize historical behaviour. They are outside
CI. A difference identifies a particular operation or consequence on that
path. Several rows can describe one issue. The counts do not estimate how
often these issues occur in simulations.

## Account ownership

`identities.csv` counts mutable accounts by object identity. Each preset
goes through `Experiments.make_agents`. A separate builder-only probe repeats
a two-trader group to check that each group creates its own account. The
ordinary network config accepts one group. The individual example follows
`examples/network_traders.jl`, creating a new budget inside each iteration.
`affected` counts the traders whose free cash changed when the probe changed
one account by one unit. This deliberate alias test never enters simulation.
`overlap` counts traders in a fresh run holding an account from the first.

## Trading paths

`calls.csv` follows two independent NetTraders starting with 1,000 cash and
10 shares each, except trader 1 has zero cash in `direct_unfunded`. The
fixtures use price 100 and quantities 2 and 1. Free balances are actual
`Budget` values. `bids1` and `asks1` are live commitments inferred from the
first trader's active orders. The intended columns use individual funding
from the stated endowments. An unfunded bid should have no live commitment.
At `credit_pending`, the seller still awaits 100 cash. The event columns
give the cumulative count, type and size of the latest row, with −1 for
absence. For a submission that size is its post-match remainder.

- `seed_order!` and checked manual adoption register live ownership without
  debiting the opening endowment. Cancelling via the strategy refunds the
  unreserved remainder. Selling a seeded ask gives a passive cash credit
  without an original share deduction.
- A NetTrader checks availability, sends an order, debits the aggressive
  fills and commits any resting remainder. A later passive update credits
  the owner. Direct `pass_order!` leaves those financial steps to the caller.
  Direct reduction and cancellation change live quantities without releasing
  previously committed resources.
- `invalid_recording` enables snapshots with missing depth. The cancellation
  handler refunds before the engine validates the request. The direct call
  checks first. Both operations start from a funded live bid.
- `duplicate_credit` intentionally delivers the same notification twice by
  hand. It probes the settlement handler in isolation. It says nothing about
  the frequency of duplicate dispatches in the scheduler.
- `empty_market` distinguishes the suppressed market buy from the submitted
  unfilled market sell. Both execute zero.

The probes invoke the existing handler with explicit model streams and
deterministic follower sides. They never add a financial policy to the
unrestricted strategies or manually correct a balance after observing it.

## Prices and arithmetic

`sizing.csv` records a buy attempt on a fresh book. The input field `raw`
is the price proposal. `limit` is the canonical price, or `Inf` for market
sizing. `history` counts extra levels seeded then cancelled before probing.
The three ladders use `price@quantity` entries separated by `|`. The helper's
`permitted` quantity is measured on the unmodified book. `submitted` comes
from the real strategy's submission remainder plus fills. There are no
other recorded requests during this measurement.

The exact comparator takes only the necessary prefix of the ladder and
funds a limit remainder at its limit. `feasible_decimal` interprets each
shortest round-trip decimal spelling as a rational number, keeping adjacent
cash inputs distinct. `feasible_binary` uses the exact rational value of the
stored Float64. Neither changes initial cash. `traversal_decimal` uses the
first convention in actual dictionary traversal order with the existing
first-ineligible stop. Comparing it with price order isolates traversal
from arithmetic. `abs_binary_residual` is the absolute difference between
observed free cash and exact stored cash less the stored-value cost of
what actually executed or rested. A residual of zero can coexist with
overbuying. A huge nominal passive value may erase cash when subtracted
and added back, or overflow before the tiny request is considered.

`cycles.csv` repeats 100 five-share reservations and cancellations. In the
partial variant, trader 2 sells one into the bid, trader 1 cancels the
remaining four, then trader 2 bids for one and trader 1 sells it back.
Both credits are delivered exactly once. `max_residual` is the maximum
absolute per-trader cash deviation at completed cycle boundaries.
`minimum_free` samples the first trader after each reservation.
