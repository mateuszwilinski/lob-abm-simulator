# Exact funding quotes, stage 1.4b-I

> **Archive.** Run the commands on this page in a clean extraction of
> `2b45c1a82af8e0c10bbbf82d56d2a4fb645c0b90` (1.4b-I). They use the
> historical Float64 funding path. The current exchange uses exact accounts.
> See [settlement checks and extraction instructions](SETTLEMENT.md).

**Live behaviour is unchanged.** NetTrader still calls the historical
`available_budget` and uses its original pooled Float64 settlement.
The new internal functions quote a maximum. They never reserve, submit,
refund or settle. A future strategy may downsize while a direct API may
reject an oversized request. Do not send an exact quote to the old ledger.

## Calling the package code

```julia
using LOBABMSimulator
const L = LOBABMSimulator
book = Book("ABC", 0.05)
context = L.money_context(book.tick_size, [100.08, 1000.0])
cash = L.cash_amount(context, 100.08)
scratch = L.FundingScratch()
price = L.unit_price(context, 100.05)
n = L.affordable_size(context, cash, 0, true, 2, book, 100.05, scratch)
@assert n == 1
@assert L.money_value(L.money_sub(cash, L.money_cost(price, n))) == 3//100
```

Derive one context from the Float64 tick and **all** starting Float64
endowments. Encode balances once. Use `money_add`, `money_sub`, `money_cost`
and `fundable` for operations on encoded amounts. Amounts are nonnegative.
Prices are strictly positive. Quantities are native Int, nonnegative for a
cost or cap, positive for a request. Use `money_value` for exact inspection
and `money_float` only for approximate reporting. Never reconstruct accounts
from reporting values. Do not mutate a promoted value's BigInt.

* Positive tick uses a common power of ten up to 10^38. The shortest
  round-trip decimal spelling of each Float64 determines its precision.
  The original TOML spelling has already been lost. Validated keys round-trip
  through the book grid. Multiply the integer tick coordinate by the exact
  decimal tick. A cent tick with cash 0.30 funds three shares at 0.10.
  Different scales cannot be added or compared for order.
* Zero tick preserves stored binary values. 0.30 funds two at 0.10.
  Nonnegative multiples of 2^-64 below 2^63 fit in signed Int128. Other
  inputs and overflowing results use BigInt multiples of 2^-1074.
  Promotion is permanent for the balance, even after cancellation to zero.
* Invalid values, grids and overdrafts raise ArgumentError. Unsupported
  decimal scales and results outside signed Int128 raise OverflowError.
  A bounded product that overflows during a capacity check instead triggers
  integer division and a cap before conversion to Int. Different monetary
  families have distinct types. No tolerance or cash rounding is used.

Give `affordable_size` free resources, a valid book and a canonical Float64
limit or `nothing` for a market order. Sales are capped by free shares
even without bids. Market buys need actual depth. Limit buys can reserve
a remainder at their limit. Count self offers exactly like other offers,
without anticipated credits. Only the consumed portion of an offer matters.

A no-cross or best-level quote uses no auxiliary price list. Deeper sweeps
scan ask keys once and retain at most the remaining demand in levels,
since every live level offers at least one unit. A max heap selects the
cheapest eligible levels, then a min heap visits them in price order. With
L levels and k retained prices, worst-case selection costs O(L log(k+1))
and O(k) temporary space, plus heap removals and visited FIFO lots. Reuse
one scratch object per caller. Its storage can grow, but its contents are
cleared before each new deep sweep. No book-maintained index is required.

## Running the local diagnostics

From the repository root with Julia 1.12.4, use new destinations. The
boundary sweep needs the ordered standard D graph from the study builder.
These commands launch full workloads sequentially. Use the desktop limits
in the benchmark notes. The review includes a guarded launcher.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
work=$(mktemp -d)
julia --startup-file=no --project=. benchmark/funding_study.jl D "$work/D" full
julia --startup-file=no --project=. benchmark/money_boundaries.jl "$work/D/network_D.csv" "$work/boundaries"
julia --startup-file=no --project=. benchmark/funding_study.jl FIFO "$work/FIFO" audit
julia --startup-file=no --project=. benchmark/funding_study.jl Z "$work/Z" full
julia --startup-file=no --project=. benchmark/funding_study.jl synthetic "$work/books" full
julia --startup-file=no --project=. benchmark/money_arithmetic.jl "$work/arithmetic"
```

D and FIFO project the historical pooled balance to the nearest cent
only for the comparison, logging the maximum residual. Z is Ae with tick
explicitly set to zero. It preserves the exact observed free cash. Each
attempt uses pre-decision stream copies, independently price-sorted asks
and the 1.4a oracle. The check matches historical submissions against
execution units plus the incoming remainder. No submission means zero.
See BUDGET.md for the historical controls. F is unrestricted.

The complete-call study samples up to 12 requests per origin, side, type,
observed size status and traversal path with Xoshiro(1401). A second run
copies the relevant real ask tables, preserving dictionary history and
FIFO quantities. Group weights are actual attempt counts. The prefix
series covers the entire request mix on pre-encoded lots. The matched
series is omitted when both sizes and lot visits agree throughout.
`float` shares the traversal with bounded Float64 arithmetic, `checked`
also validates the grid, `wide` uses BigInt units, `exact` uses the package
and `legacy` uses the live helper. The latter does different work.
`fresh` includes creating scratch for each deep synthetic call.

Batch 0 warms each series. Two blocks of 11 measured batches reverse
variant order. Results are consumed and verified outside each timer.
GC stays enabled. The physical limits and durations are observations,
never CI assertions. Compare exact minus ordered Float64 within the same
class, block and batch. Weight class means by their total counts to project
incremental cost under a fixed request mix. This cannot measure future
integrated performance or predict changes to submitted orders.
