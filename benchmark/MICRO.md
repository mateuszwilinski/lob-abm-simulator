# Focused microbenchmarks

Use Julia 1.12.4 from the repository root with a new output directory.

```sh
export JULIA_LOAD_PATH="@:@stdlib" OPENBLAS_NUM_THREADS=1
julia --startup-file=no --threads=1 --project=. benchmark/micro.jl --out results/micro --reps 51
```

By default the script generates B and D using the desktop runner in temporary
storage. To use the archived inputs, set `LOB_REFERENCE` to the directory
containing `B/network_B.csv` and `D/network_D.csv`. No network simulation
is run here. The probes use only the traders and their ordered neighbors.

Each case warms up once. A repetition times one operation or batch with
Julia's `@timed`, including the return value. Fixture construction, mutable
state reset, stream construction, result checks and cleanup happen outside the timer.
The matching fixtures bind owners and seed an increasing-ID book before timing.
Read-only inputs can be reused. Temporary CSV writes include opening and
closing each file. No extra packages are required.

- `raw.csv` stores elapsed `ns`, cumulative `allocated_bytes`, allocation
  count, `gc_ns`, `compile_ns` and `output_bytes` per repetition. Divide
  by `batch` for the mean per call within a batch. `work` is a case-specific
  count described below.
- `summary.csv` reports median, Q1, Q3 and IQR for each metric per case.
  Times include timer overhead and any GC pauses. Very fast operations
  can approach the clock resolution. Use the standard workload measurements
  for end-to-end costs.

| Case | Fixture and measured operation | Work |
| --- | --- | --- |
| match_single, match_across | 64 one-unit orders per side. One market buy consumes the first four asks at one price or four consecutive prices through `pass_order!`. Recording is off. FIFO IDs and the resulting best ask are checked. | Executions |
| cancel_best | Remove the sole order at the best of 64 asks using `cancel_order!`. | Cancellations |
| best_ask | Reset the cached best ask and call `update_best_ask!`. | Ask prices scanned |
| enqueue_legacy, dequeue_legacy, enqueue_calendar, dequeue_calendar | 3,000 activation dictionaries from 1,000 B traders, seed 17. Insert the last 192 into a fresh 2,808-message queue or remove the first 192 from a fresh full queue. | Messages |
| propagate_legacy, propagate_calendar | 128 calls to `msgs_to_neigbors` using a self-initiated limit order and the highest-degree node from each graph. The name records its degree. Seed 17 resets once per batch. Only message creation and counting are measured. | Replies generated |
| snapshot | `take_snapshot` on both sides. Check prices and aggregated volumes. | Price levels returned |
| collect, sort | Collect both sides' dictionary keys or sort previously collected keys, including the copies made by `sort`. | Keys |
| volume | Aggregate order sizes for the first d prices on both sides with the sorted prices supplied. | Orders summed |
| construct | Build the initial mutable arrays, static vectors and empty `Snapshot` at runtime depth d. | Snapshots |
| store | Append a prebuilt immutable snapshot 128 times through `save_snapshot!` to a new simulation dictionary with an empty `Vector{Snapshot}`. | Snapshots |
| csv_mid, csv_events, csv_snapshots | First 1,000 rows of each stream from a 10,000-unit classification fixture, seed 17, shifted shocks and depth 10. The shared writers are checked for row and column counts. | Rows |

The queue cases use the same inputs for `PriorityQueue` (legacy) and
`EventCalendar` (calendar). After timing, each fixture drains the remaining
queue and checks identity and order. The legacy reference is drained directly
to preserve heap ties. The calendar reference uses a stable sort by time and
numeric priority, retaining insertion order within ties. These are raw queue
operations. Trading winner selection runs separately in the full simulation.

The propagation cases label the priority generation path. `legacy` samples
each follower priority as before, while `calendar` uses priority 2 with no
such draw. Contact trials and delays use separate per-trader streams in
both paths. Extra legacy priority draws cannot shift those streams. Compare
the recorded `work` for each batch.

In snapshot names, n counts prices per side, d is the requested depth per
side and density counts one-unit orders per price. The snapshot component
probes use the corresponding expressions in `src/market_state.jl` or the
real storage function. These are **independent probes**. Their input types,
temporary lifetimes and outputs differ from the combined extraction path.
Do not add them up or infer speedups directly from them.
