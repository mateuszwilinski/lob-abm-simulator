# Order validation and observation probes

Run from the repository root with Julia 1.12.4. The destination must be new.

```sh
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
out="$(mktemp -d)/probes"
julia --startup-file=no --project=. benchmark/probe_orders.jl "$out"
cat "$out/summary.csv"
```

These opt-in probes record current behaviour outside CI. An exception in a
probed call is a result to inspect. The script makes no pass/fail assertions
about malformed requests. Each request gets a fresh book. No subsequent
order trades against a malformed level.

- `summary.csv` lists the intended guard or policy question, the last stage
  attempted, the outcome, any exception class, changed state components and
  added history rows. A returned call may still have damaged state.
- `probes.toml` contains the complete before and after records, including the
  request, price queues, owner entries, all event fields and snapshots.
  `shared_quantity` checks identity of the mutable size reference. A
  constructor exception leaves the request empty. The `mutated_*` cases
  change a valid incoming request's size reference before submission.
- `lock.toml` follows the side selection and direct placement used in
  `Experiments.fill_book!` with two controlled raw prices and fixed owners.
  This demonstrates a possible lock. Its incidence in a seeded run requires
  inspecting that run's own initial book.
- `depth.csv` preserves the returned row order, signed aggregate quantities
  and first arrival indices. The implementation traverses bid then ask
  dictionary keys. Compare by side and price across Julia versions.
- `rounding.csv` gives the input, its predecessor or successor in Float64,
  the quotient for positive ticks and the actual constructor output.
  At a cent tick both `100.005` and `nextfloat(100.005)` divide to
  `10000.5` on the reference platform. The rounding policy for decimal
  inputs and the handling of off-grid and nonpositive prices remain open.

## Small reproducers

Unless stated otherwise, the starting ask is order 41, owner 1, size 5 at
101 on ABC. The valid owners are 1 and 2. Recording includes two levels.

- **Unknown owner.** Buy six units at 101 for owner 99. Compare
  `unknown_limit_6` with `unknown_limit_5` and the market equivalents.
  Each should raise `ArgumentError` before any execution.
- **Cancellation history.** Pass a bid for owner 2 of size 2 at 99 with
  ID 41 to cancellation for owner 1. Compare the order removed with the
  fields of the appended type-3 event in `cancel_substitute`.
- **Stale amendment.** Add ask 7 at 101 for owner 2, cancel order 41, then
  reduce the cancelled object to three units. Check the second queue
  position against the active owner entries in `modify_cancelled`.
- **Duplicate identity.** A crossing order reusing ID 41 for owner 1 in
  `duplicate_crossing` should fail before matching. Distinct orders from
  the same agent can still trade.

On rejection the request, queues, owner entries and recordings should all
remain unchanged. The lock and depth probes deliberately insert raw orders
for observation only. The invalid tick cases construct `Book` and
`LimitOrder` directly. A nonfinite rounded price fails the submission check.
The experiment configuration layer separately validates tick settings.
