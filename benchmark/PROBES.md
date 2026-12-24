# Order validation and observation probes

Run from the repository root with Julia 1.12.4. The destination must be new.

```sh
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
out="$(mktemp -d)/probes"
julia --startup-file=no --project=. benchmark/probe_orders.jl "$out"
cat "$out/summary.csv"
cat "$out/lock.toml" "$out/initialized.toml"
```

These opt-in probes record current behaviour outside CI. An exception in a
probed call is a result to inspect. Each probe starts with a fresh fixture.
No subsequent order trades against a malformed level.

- `summary.csv` lists each intended guard, the last stage attempted, outcome,
  exception class, changed state components and added history rows. The
  35 original names remain available. Nine further cases isolate the
  constructor and submission checks.
- `probes.toml` contains exception messages and before and after records,
  including the request, price queues, owner entries, binding, seeding
  phase, accepted IDs, live quantity count, events and snapshots.
  `shared_quantity` checks identity of the mutable size reference.
  A `book_constructor` exception leaves just the clock and empty history.
  A `constructor` exception leaves a valid book and an empty request.
  The `mutated_*` cases change a valid incoming request's size before
  submission.
- `lock.toml` deliberately bypasses checked setup with low-level
  `place_order!`. The bid of 99.996 and ask of 100.004 both round to
  100.00 on the cent grid. This raw demonstration is for observation only.
- `initialized.toml` feeds the same controlled proposals through
  `Experiments.fill_book!`. The network owner sampler uses seed 17.
  The corrected quotes should be 99.99 and 100.01 around a fundamental
  of 100.00. These fixed proposals demonstrate the collision rule.
  Inspect each full run's initial book to establish whether it needed repair.
- `depth.csv` preserves the returned row order, signed aggregate quantities
  and first arrival indices. The implementation traverses bid then ask
  dictionary keys. Compare by side and price across Julia versions.
- `rounding.csv` gives the input, its predecessor or successor in Float64,
  the quotient for positive ticks and the actual constructor output.
  At a cent tick both `100.005` and `nextfloat(100.005)` divide to
  `10000.5` on the reference platform. Nearest rounding with ties to
  even maps both to 100.00. A zero tick preserves the original price.

## Small reproducers

Unless stated otherwise, the starting ask is order 41, owner 1, size 5 at
101 on ABC. The valid owners are 1 and 2. Recording includes two levels.

- **Unknown owner.** Buy six units at 101 for owner 99. Compare
  `unknown_limit_6` with `unknown_limit_5` and the market equivalents.
  Each should raise `ArgumentError` before any execution.
- **Cancellation history.** Pass a bid for owner 2 of size 2 at 99 with
  ID 41 to cancellation for owner 1. The original ask and event history
  must stay unchanged in `cancel_substitute`.
- **Stale amendment.** Add ask 7 at 101 for owner 2, cancel order 41, then
  reduce the cancelled object to three units. Only ask 7 should remain in
  the queue and owner entries in `modify_cancelled`.
- **Duplicate identity.** A crossing order reusing ID 41 for owner 1 in
  `duplicate_crossing` should fail before matching. Distinct orders from
  the same agent can still trade.
- **Tick checks.** Compare `tick_*` at book construction with `order_tick_*`
  at standalone order construction on an otherwise valid fixture.
- **Price checks.** Compare `price_*` at order construction with `raw_price_*`
  at submission after direct field construction. `off_grid` builds an
  unrounded 100.004 bid for a cent book. Submission must reject it without
  changing the order.

For every rejection, inspect the precise error, unchanged state and zero
added history. The script records these observations even when a guard
behaves unexpectedly.
