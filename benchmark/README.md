# Desktop measurements

The [NetTrader cascade audit](cascades/README.md) traces scheduled contacts,
order admissions and unfinished cascades on four fixed D paths.

For initialization without trading, see the [opening liquidity study](opening_study/README.md).
It compares natural owners and a fixed, feasible opening across six budget regimes.
The [funding dynamics pilot](funding_dynamics/README.md) follows NetTrader requests
through admission, settlement and forwarding, including a supplementary five-share arm.
The [paired funding study](paired_funding/README.md) applies those checks to
100 fresh seeds on graph D, with matched opening volumes and seed-level uncertainty.

See [exchange settlement](SETTLEMENT.md) for per-owner accounting checks,
fixed-flow replay, operation benchmarks and [historical funding
commands](SETTLEMENT.md#archived-controls). Since 1.4c each NetTrader
finances opening orders from its full individual endowment. Network
population changes also change aggregate resources. Compare activity counts
alongside runtimes, especially when comparing to a pooled revision.

Run from the repository root with the committed manifest and Julia 1.12.4. Use
one Julia thread and one case at a time. Every invocation requires a new output
directory. Start with small pilots.

```sh
export OPENBLAS_NUM_THREADS=1
julia --threads=1 --project=. benchmark/run.jl --mode smoke --out results/pilot
julia --threads=1 --project=. benchmark/run.jl --mode standard --out results/standard
```

The default selection is A, B, E, E10, F, run sequentially. Select a subset or
a single case with `--cases`. Standard mode defaults to five measured repetitions,
smoke and extended to one. Override with `--reps N`. For process-wide memory on
macOS, launch a fresh process for each case.

```sh
/usr/bin/time -l julia --threads=1 --project=. benchmark/run.jl --mode standard --cases B --reps 1 --out results/rss-B
```

The reported maximum resident set size includes startup, compilation, graph
generation, warm-up, measurement and export. Monitor memory pressure and swap.
Pilot D **separately** with wall-time and memory limits before attempting its
standard workload. A hub can trigger rapidly growing activity. Stop a case
under memory pressure, sustained swapping or runaway activity. Treat an
interrupted case as incomplete and keep its completed sample rows.

| Case | Population and input | Standard horizon | Default recording |
| --- | --- | ---: | --- |
| A | 1,000 default NetTraders, empty graph | 72,000 | Mid-price |
| B | As A, periodic 25 × 40 extended lattice | 72,000 | Events |
| C | As A, Erdős–Rényi with fixed edge count | 72,000 | Events |
| D | As A, Barabási–Albert with complete initial graph of 9 and 4 attachments per new vertex | 72,000 | Events |
| E | 1,590 traders from simple.toml | 8,000,000 | Events |
| E10 | Same as E | 8,000,000 | Events and 10 levels per side |
| F | 1,590 traders from classification_2026.toml | 720,000 | Events |

Every case records mid-prices and uses simulation seed 17. F has an unrounded
price tick of 0.0. All others use 0.01. Network inputs use graph seed 1 for
random graphs. The generator writes 4,000 undirected edges of weight 0.0625
for B through D in Graphs.jl iteration order. It verifies graph size, order and
weights and stores the original edge file with the measurements. Case A has
an empty file. Existing networks under `data/nets` are never used or modified.

E and E10 are **shortened computational workloads**. Shocks move to quarters
of the shorter horizon. Smoke mode shortens the network cases to 4,000,
E/E10 to 80,000 and F to 50,000. The smoke E runs do not activate chartists.
Extended mode explicitly selects 720,000 for the networks and 36,000,000
for E/E10. F stays at 720,000. For additional recording comparisons select
`--recording mid`, `--recording events` or `--recording snapshots` (depth 10).
Large runs and extra recording combinations can exceed desktop resources.

## Measurement protocol

The runner uses the drivers' setup, simulation and CSV export functions.
One discarded warm-up per case uses the same population and recording path.
Its horizon is capped at 4,000 for networks, 4,100,000 for E/E10 to include
chartists, and 50,000 for F. Every sample starts from fresh state after a
full garbage collection. The runner times each phase with Julia's `@timed`.
Graph generation, checksums, activity counting and result reporting are
outside these phases. Simulation CSVs are exported to temporary directories,
sized after closing the files and then discarded.

- `raw.csv` contains one row per completed repetition, with seconds, cumulative
  allocated bytes, allocation counts and GC seconds per phase. Allocated bytes
  differ from peak resident memory. Throughput divides the horizon by simulation
  seconds. Output bytes cover only the simulation CSVs.
- `summary.csv` contains the sample count, median, lower and upper quartiles
  and their difference (IQR) per metric for completed cases. One repetition
  provides no estimate of dispersion.
- `groups.csv` records F submissions by group and repetition when events are
  enabled. Only event types 0 and 1 count as submissions. Types 3 and 4 are
  cancellations and executions. Scheduler message counts are unavailable
  from the unmodified simulator. Disabled recording cannot supply event counts.
- `network_<case>.csv` preserves the input. Its SHA-256 digest is in `raw.csv`.

## Controlled measurements and scaling

[CPU, sampled allocation and inference instructions](PROFILING.md) and
[focused microbenchmarks](MICRO.md) accompany the controlled study. None of
these entry points run in CI. The original runner above retains its original
warm-up schedule and CSV schema.

Run one case per fresh process with a new output directory. Set
`JULIA_LOAD_PATH="@:@stdlib"` and `OPENBLAS_NUM_THREADS=1`. The last argument
is a positive repetition count or `pilot` for one repetition at the smoke
horizon. Pilot D separately. Limit each D process to 90 seconds and 1.5 GiB
RSS, other processes to 300 seconds and 2.5 GiB. Monitor pressure and swap.
These limits are external to Julia. The local measurement archive includes
the macOS monitor and the exact sequence of commands.

```sh
julia --startup-file=no --threads=1 --project=. benchmark/study.jl N2000 results/pilot2000 pilot
julia --startup-file=no --threads=1 --project=. benchmark/study.jl B results/B 5
julia --startup-file=no --threads=1 --project=. benchmark/study.jl E results/E 5
julia --startup-file=no --threads=1 --project=. benchmark/study.jl E10 results/E10 5
julia --startup-file=no --threads=1 --project=. benchmark/study.jl E10 results/E10r 5
julia --startup-file=no --threads=1 --project=. benchmark/study.jl E results/Er 5
```

The standard cases A–F and E10 use the settings above. Ae enables events on
A's empty graph. The additional points each change one input. Use three
repetitions for each, reusing B, E and E10 at the shared points.

| Cases | Change |
| --- | --- |
| N500, N2000 | B with 20 × 25 or 40 × 50 traders, retaining degree 8 |
| T36, T144 | B at 36,000 or 144,000 units |
| Em, E1, E5 | E with only prices, or with events and depth 1 or 5 |

The workloads use the calendar's default random tie rule, neutral type ranks
and a tie seed derived from 17. See the [stream roles and pairing
contract](../README.md#paired-experiments-and-model-rng-v1). Setup includes
two initial liquidity streams. Simulation includes per-trader stream
construction. Compare work counts and recording loads alongside times
across revisions. To inspect continuations, copy the actual role generators
and calendar RNG. Julia's default RNG cannot stand in for these streams.

The study saves the resolved config and ordered graph. When `LOB_REFERENCE`
points to the archived input root, it checks the original graph bytes for
standard network cases before warm-up. Network size variants generate their
own graphs. Each process runs the exact workload once for warm-up (rep 0),
then measures fresh states after full collections. The default experiment
path runs without an observer. The following tables are appended as work
finishes. Keep completed rows if a process stops early.

- `times.csv` records per-phase seconds, allocated bytes, allocation counts,
  GC and compilation seconds. Sum setup, simulation and export per repetition
  before computing shares and quartiles. The remaining rows time each writer
  again on that repetition's result, including close. Exclude these from total
  phase time. File-system cache and GC differences can affect the two passes.
- `hashes.csv` records stream sizes and SHA-256 outside timers, including
  warm-up, separate writer measurements and diagnostics. Every subsequent
  digest must agree with the corresponding warm-up. Compare against the
  archived pre-change hashes separately. Temporary simulation files are
  deleted after validation.
- `activity.csv` comes from one fresh untimed run (rep −1 in the hashes).
  A private observer in the same simulation loop counts completed actions,
  enqueues including initialization, dequeues and maximum queue occupancy.
  Every dequeue is a completed action on a successful run. The cutoff observes
  the first future message without removing it. Earlier revisions could count
  one extra dequeue or leave same-time work pending at the horizon.
  The separate selection callback counts non-settlement activations as
  `decisions`, including cancellations. A `tied_decisions` count increases
  each time at least two decisions remain eligible after applying rank and
  priority. With no intervening arrivals, k equal decisions contribute k−1
  ties, even under FIFO. `max_eligible` records the largest eligible decision
  count at a selection. The counters exclude priority-zero updates.
  Self and propagated counts classify network order actions by message
  origin, including attempts blocked by the budget.
  Events count only recorded activity. A has no event data. Final book and
  agent state are compared against the uninstrumented warm-up with NaN-aware
  equality and FIFO order within each price.
