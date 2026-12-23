# Desktop measurements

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
