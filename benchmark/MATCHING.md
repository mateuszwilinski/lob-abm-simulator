# Checking ordered requests

Run from the repository root on Julia 1.12.4. The package tests use seeds
1–10 with 200 commands each. The independent local check defaults to seeds
1–100 with 1,000 commands each. Every output directory must be new.

```sh
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test()'
out=$(mktemp -d)
julia --startup-file=no --project=. benchmark/check_matching.jl "$out/local"
julia --startup-file=no --project=. benchmark/check_matching.jl "$out/ci" 10 200
```

[The reference matcher](../test/matching/reference.jl) is test-only. It scans
a flat list for the best eligible price and earliest arrival. A partial fill
retains priority. An explicit reduction assigns a new sequence even within
one timestamp. Orders belonging to the same owner remain eligible.

[The generator](../test/matching/differential.jl) uses a separate Xoshiro per
seed and chooses live targets from the reference. Seeds cycle through raw
Float64 prices, integer cents and integer quarter units. Only prequantised
prices go through positive-tick matching comparisons. Rounding has dedicated
tests and [opt-in probes](PROBES.md).

[The adapter](../test/matching/checks.jl) compares every request against the
model, including messages, observations after each recorded fill and the
owner map once the public call returns. It checks all price levels and signed
volumes independently of dictionary traversal. The quantity ledger accounts
for each order's incoming and later passive fills, reductions, cancellations,
expired market volume and live remainder. Total traded units count fills once.
The adapter also checks the registered owner dictionaries and accepted IDs,
including retired orders. Shuffled streams use the default general policy.
The package tests also replay increasing IDs with gaps against the same
reference. The [rejection tests](../test/test_rejections.jl) save both
quantities and handles, queue and owner iteration order, registry bindings,
quotes, ID history and recordings before invalid calls.

All seeds record five levels. Seeds 1–3 also run with recording off, events
alone and two levels. Those repeats do not add to the totals in `coverage.csv`.
`multiple_fills` and `multiple_prices` count aggressive requests. A passive
partial is a fill leaving positive passive size. `same_time` counts consecutive
requests at the same time. A large request has size 100. Coverage is flushed
after each seed. The first failing step stops the run and writes its prefix,
configuration and state to `first_failure.jl`. Replay from the repository root
with `julia --startup-file=no --project=. "$out/local/first_failure.jl"`.
The seed and total command count both matter because the ID permutation is
generated up front.

Use the [self-trading diagnostic](SELF_TRADING.md) separately for simulated
agent populations. These ordered-request checks isolate book operations
from scheduling, budget management and network propagation.
