# Accounting reference and historical budget diagnostics

> **Archive.** Run the commands on this page in a clean extraction of
> `2b45c1a82af8e0c10bbbf82d56d2a4fb645c0b90` (1.4b-I). They use the
> historical Float64 funding path. The current exchange uses exact accounts.
> See [settlement checks and extraction instructions](SETTLEMENT.md).

These checks describe the reviewed 1.3d simulator. They add no simulation option.
Run the package tests for the intended rules and the small, agreeing production
fixture. Run the diagnostics separately to see discrepancies.

## Two intended regimes

* **Individually constrained.** Give every trader its own full (cash, shares)
  endowment. For default, active and budget the pairs are (500,000, 5,000),
  (10,000, 100) and (200, 2). Opening orders consume those endowments.
  No borrowing, short sales or use of someone else's resources.
* **Unconstrained.** Allow unrestricted trading in heterogeneous experiments,
  including classification. The small test reference can track signed changes
  for verification. The classification diagnostic runs without accounts.

In the longer term each built-in family can use either regime. Sharing one
budget belongs to historical replay. No regime switch is implemented here.

The independent `test/accounting/reference.jl` takes validated final prices and
stores quantities by value in arrival order. It settles a decision completely
before returning. It has no production order, scheduler or budget dependencies.
Use exact decimal units or ratios for grid tests. Passing a Float64 to the
reference market instead denotes its exact stored binary rational. The
cent comparator in the historical study uses Int128 cash and bounded products.

A buy funds the cheapest eligible FIFO prefix, up to demand and free cash.
Charge the quantities actually taken, then fund a limit remainder at its limit.
Self-fills cannot finance the incoming request. A sale uses free shares. Reserve
only the live limit remainder. On a fill consume the passive commitment and
transfer the trade value and shares once. Self-fills leave totals unchanged.
Cancellation or expiry frees the outstanding commitment. A reduction releases
the difference and moves the order to the back. A failed operation gives no
credit. The reference checks live commitments, individual balances reconstructed
from signed fills and separate conservation of cash and shares after each step.

With no offers, a market buy currently has zero priced capacity. With no bids,
a funded market sale can be submitted and expire in full. Keep requested size,
capacity, available depth, submission, execution, resting remainder and expiry
separate. A different information policy for empty markets is outside this check.

## Run locally

Use Julia 1.12.4, the repository manifest and a fresh destination. Run sequentially.
The pilot builds the ordered graph. The studies verify its SHA-256. Monitor D at
90 seconds and 1.5 GiB per process, F at 300 seconds and 2.5 GiB. See also
[small probes](BUDGET_PROBES.md) for the diagnostic call paths and numeric examples.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
work=$(mktemp -d)
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test(;allow_reresolve=false)'
julia --startup-file=no --project=. benchmark/budget_study.jl D random "$work/pilot" pilot
julia --startup-file=no --project=. benchmark/opening_budget.jl "$work/pilot/network_D.csv" "$work/opening"
julia --startup-file=no --project=. benchmark/probe_budget.jl "$work/probes"
julia --startup-file=no --project=. benchmark/budget_study.jl D random "$work/random"
julia --startup-file=no --project=. benchmark/budget_study.jl D fifo "$work/fifo"
julia --startup-file=no --project=. benchmark/budget_study.jl F random "$work/F"
cmp "$work/random/sources.csv" "$work/fifo/sources.csv"
```

`opening_budget.jl` reads actual sampled owners and final repaired quotes.
The budget sweep overlays seeds 1–100 and ticks 0 and 0.01 on the saved
`net_budget.toml`. The impossible setup overrides the group's cash and shares
to 1 and 0. Rows in `orders.csv` are one-unit opening orders. Check per-owner
bids and asks independently. Count a pooled account once by object identity.
The funded-pool columns in `transitions.csv` subtract remaining commitments from
the same initial pool solely to isolate the opening effect.

## Reading the study

Each job builds fresh states for warm-up, ordinary simulation, capture of
stream references only, and the full diagnostic. Check CSV and midpoint
hashes, live ownership, order of pending messages, ID counters and dynamic
state across all four passes. Compare the next 12 UInt64 values from copies
of the captured generators, including the calendar. Temporary exports are
discarded. `times.csv` separates setup, simulation and export from checking.
The diagnostic includes observation and its own compilation costs.

* `activity.toml` counts completed handlers, including no-ops. The study checks
  every type-4 execution against its priority-zero reply in order. At each D
  decision it observes the fully settled pool and live book before the handler.
  It also checks the terminal state. `settlement.csv` reports blocks of at most
  1,000 such boundaries including boundary zero. Error is measured against
  initial free resources **plus** the unreserved opening commitments. Rebuild
  commitments from actual events and compare to a full scan at every boundary.
* The D diagnostic reads copies of the correct source or follower generator
  before dispatch. It checks source marks against the handler callback, follows
  cancellation targets and uses the existing historical helper only to predict
  the observed decision. Each attempt allocates an ID including budget vetoes.
  Sum all preceding linked fills and the final remainder to recover a submission.
  A fully executed order has a submission row. A veto has none.
* `sizes.csv` is a frequency table. Multiply each quantity by `count` when
  summing. The independent comparison projects pooled cash to nearest cents
  only here, and verifies that ask prices are canonical cents. Compare actual
  size to the same traversal with exact arithmetic, then compare this to the
  stable price-ordered reference. `differences.csv` is present for discrepancies.
  Its ladders give cents × quantity, separated by pipes, up to the request or
  the first ineligible level. The diagnostic only evaluates visited states.
* `absent` means no opposite quote. `insufficient_depth` counts eligible depth
  below demand, including non-crossing limits. Limits may still rest. `cash`
  means affordable below demand for limit buys, or below the smaller of demand
  and depth for market buys. `inventory` means shares below sale demand. These
  flags can overlap. `full`, `reduced` and `zero` refer to submitted size.

### Digest convention

All hashes use SHA-256. CSVs hash writer bytes. Midpoints hash native Float64
bytes (little endian on the reviewed M1). Text below is UTF-8 with LF.
`sources.csv` sorts by owner and action. Its per-clock hashes cover the start
and all attempts in occurrence order, tab-separated time, renewal and marks
(Float64 bits as f plus 16 hex digits, Boolean as b0/b1). The file hash covers
all three families. `attempt_sha256` covers order attempts in dispatch order,
tab-separated ID, time, owner, size innovation, price innovation, final price,
pre-decision account fields and the size row without count, using Julia printing.
An absent price innovation uses NaN and a market limit uses Inf.

`econ` serializes book flags and quotes, levels best first with FIFO tuples,
then agents by ID with order-map iteration order and budget values. The graph
has a separate hash. `remaining!` drains a completed calendar in raw order
using the fixed message columns in `budget_study.jl`, Julia display, tabs and
a dash for missing fields. Stream hashes use owner ID (book first), role and
12 copied draws as 16-digit hex, tab-separated. `input_sha256` excludes
cancellation target and propagation roles. The full model digest also covers
these endogenous roles. The tie stream is listed separately.

## Historical assertions for the next implementation

Keep today's expectations for historical runs. When funding changes, revisit

* `test_reproducibility.jl:58–60` for one distinct account per trader and
  post-seeding free balances. Keep between-run isolation.
* `test_scheduler.jl:198` for shares reserved by both opening sellers.
* `test_scheduler_trading.jl:53–55,79–80` for the deliberately pooled fixture.
  Check each funded owner and the self-fill separately while preserving the
  update order and the reader's view of settled credits.
* `test_prices.jl:100–104` if the raw helper or monetary representation changes.
  The canonical bid must still permit nine shares. Preserve the suppression
  and ID checks.

The other five strategies use exchange calls without NetTrader budget handling.
This includes maker replacement, taker chunks and the heterogeneous agents'
expiry and inconsistent-order paths. Raw placement and manual edits of order
maps or quantities do not provide checked accounting. The probes keep such
setup separate from accepted exchange operations.
