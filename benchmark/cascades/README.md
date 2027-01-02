# NetTrader cascade audit (1.5a)

See [how NetTraders share decisions](../../README.md#how-nettraders-share-decisions)
for the rule that gives each admitted order one contact round.

This opt-in experiment follows scheduled occurrences on the default EventCalendar.
It uses the live simulator and its private callbacks. The simulation package never
loads these files. All four D cases use 1,000 individual accounts, the natural
100-unit opening, 72,000 slots, seed-1 graph, constant fundamental 100, a cent
grid and random ties with neutral ranks. B means shares per owner with 100B cash,
including opening commitments. Both budgets are finite. See [design.toml](design.toml).

## Reproduce

From the repository root use 64-bit little-endian Julia 1.12.4 on PATH,
the committed manifest and Python 3.11+ with its standard library. On macOS
and Linux the launcher reuses the desktop process guard. Use new destinations.
Run the two-seed command *instead of* the seed-17 command for the full check.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
d=$(mktemp -d)
julia --version
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test(;allow_reresolve=false)'
b=benchmark/cascades
julia --startup-file=no --project=. "$b/tests.jl" "$d/one" one
julia --startup-file=no --project=. "$b/tests.jl" "$d/fixtures"
python3 -B "$b/test_reconcile.py"
python3 -B "$b/run.py" "$d/pair" seed17
python3 -B "$b/verify.py" "$d/compact-pair" seed17 "$d/pair"
# Both seeds
python3 -B "$b/run.py" "$d/raw" all
python3 -B "$b/verify.py" "$d/compact" all "$d/raw"
python3 -B "$b/verify.py" "$d/compact" all
```

The Python launcher starts the following Julia workers sequentially for each
case. The single-case equivalent below omits the resource sampler. Use the
launcher to generate process receipts for verification.

```sh
for seed in 17 20813; do  # use 17 alone for the pair
  for B in 100 5000; do
    for mode in ordinary trace; do
      julia --project=. --startup-file=no --threads=1 --heap-size-hint=680M \
        benchmark/cascades/study.jl "$d/$seed-$B-$mode" "$seed" "$B" "$mode"
    done
  done
done
```

Each worker warms up on 2,400 slots of the same constant path. Each ordinary
worker runs a fresh public simulation and a fresh capture-only replay. Capture
exposes the per-owner streams without installing dispatch observers. Each trace
worker runs another fresh state. Setup, simulation and final trace reconciliation
have separate timing rows. Trace simulation includes stream prediction, mirror
checks and writing detailed records. RSS includes compilation and warm-up.
The launcher preserves partial results on failure. Only complete jobs are eligible
for the compact report. Configurations in compact folders use the adjacent
`network.csv`. The workers generate the same bytes as `network_D.csv`.

## How to read the records

An occurrence is a calendar insertion, uniquely numbered within one run. An
attempt is a limit or market dispatch. A source has `info === nothing`. On
delivery a follower has the last sender in `info` and inherits kind and side.
Every source attempt starts a root even when it fails funding. A source
renewal becomes a new root only on dispatch. Cancellation clocks and credits
have no cascade. Use owner, kind and source ordinal for cross-budget pairing.

* The selection callback sees the removed entry. The completion callback
  assigns the last n insertion numbers to its n replies. A renewal precedes
  all contacts and updates follow them in fill order. A ticket stays live
  only until selection or final inspection. Contacts recorded in insertion
  order are predictions until their actual payloads match at one of these
  two points. No unmatched ticket may remain. Small tests additionally check
  every inserted occurrence on copies of the heap and active buffer.
* The input observer checks source marks and next times. The tracer samples
  copies of the appropriate pre-handler streams and verifies mark, contact and
  delay continuations. It reuses the independent heterogeneous funding mirror.
  Each pending credit is verified against the actual update object. Ordered
  execution and submission records must match all nine predicted fields.
* Python independently replays the insertion ranges, chosen positions, edges,
  pending occurrences, depth, price-time matching and order events from the
  streams. It checks sender exclusion, topology, monotone generation,
  inherited kind and side, source ordinals, renewals and cancellation targets
  in the live book. Submission size equals the remainder plus linked fills.
  The Python check relies on the Julia mirror for affordability and draws.
* In local `attempts.csv`, Q is requested, U is depth-eligible, A is admitted,
  X is immediately executed. U equals Q except for funded market buys capped
  by visible asks. Q−U measures absent priced depth, U−A a financial restriction.
  Zero U leaves financial capacity untested. Limits can rest, sales can expire
  and unrestricted markets can expire on either side. An attempted ID is
  allocated even when A is zero. `before` counts previous event rows. A child
  sequence of zero means none. `edges.csv` has one row per sent follower.
  No mark or order ID is assigned to an undelivered child. `pending.csv`
  includes every future clock as well. `dispatch.csv` gives every handler's
  actual selected sequence, priority, eligible count, choice and reply range.
* Each row of `roots.csv` includes the source itself and reports followers
  separately. Participants count distinct owners per root including the source.
  Repeat visits equal processed attempts minus participants. Equal messages
  can belong to distinct parents. `identical_pending` counts sends with another
  identical payload still waiting. Elapsed time ends at last delivery and
  maximum generation excludes pending work. A childless root has both zero.
* `windows.csv` uses disjoint inclusive 18,000-slot windows. Message lifetimes
  independently supply pending counts at each boundary. For each root, prior
  pending plus sends equals deliveries plus new pending. Open activity at the
  boundary counts cumulative activity of roots still open there, including
  earlier starts. `generations.csv` groups pending sends by parent generation.
  `status.csv` separates complete and open roots and submitted and suppressed
  sources. `disposition.csv` counts trials on positive links and eligible links
  after excluding the previous sender. `triggers.csv` uses messages as the
  denominator for zero-fill send shares and submissions for zero-fill order shares.
* `pairing.csv` hashes owner, ordinal, time, renewal, size and price innovation
  bits and side in owner/ordinal order by role (seven little-endian 64-bit words).
  Initial clocks use ordinal and time zero. Absent marks have zero bits and
  absent side is −1. All role records are compared before hashing. The pending
  totals include the next renewal beyond T. Cancellation targets may differ.
  For each seed and each budget, the verifier checks `matched` separately
  against limit and market counts in `roots.csv` and `cancel_attempts` in
  `exchange.csv`. Suppressed sources and cancellations with no live target
  count when their clocks fire. Scheduling a clock alone never counts.
* Fingerprints use SHA-256. Midpoints are native Float64 bits, events nine
  little-endian words in CSV field order including the Float64 price. The
  prior control serializer in `heterogeneous_funding/common.jl` covers quotes,
  FIFO orders, owner keys, exact account tuples, pending payloads in raw
  removal order and twelve scalar UInt64 continuations from each copied RNG.
  A second digest binds each pending sequence to time and priority. The queue
  serializer receives a deep copy. `local.csv` lists the detailed file hashes.

Omitting the raw directory from verification recomputes the window, generation,
status and trigger checks from compact records. Rechecking individual links or
random draws requires regeneration. Use these runs for engineering checks only.
Open cascades are right-censored. Completed roots alone are selected by the
cutoff, and aggregate follower/source ratios mix complete and incomplete roots.
