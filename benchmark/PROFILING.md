# CPU, sampled allocations and inference

Run each command as a fresh process in the repository root with Julia 1.12.4,
the committed environment and the same resource limits as the standard runs.
Use a new directory each time. The profiler uses only Julia standard libraries
and existing experiment dependencies.

```sh
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
julia --startup-file=no --project=. benchmark/profile.jl B simulation cpu results/B-cpu
julia --startup-file=no --project=. benchmark/profile.jl E10 export alloc results/E10-export-alloc
julia --startup-file=no --project=. benchmark/profile.jl E10 simulation inference results/E10-types
```

Choose B, D, E, E10 or F for simulation and E, E10 or F for export. The
optional fifth argument sets the number of CPU captures or the allocation
sampling probability (at most 0.01). Reduce that probability first under
memory pressure. For inference use B and E10 to exercise both agent families.
Each invocation warms up the exact workload, profiles the selected phase only
and hashes every temporary CSV before deletion. A new setup immediately
precedes each simulation. Set `LOB_REFERENCE` to an archived input root to
require matching `B/network_B.csv` or `D/network_D.csv` for those cases.
Compare `hashes.csv` with pre-change digests separately. Rep 0 is the
unprofiled reference checked internally against each repetition.

| Case | CPU repetitions, simulation / export | Allocation sample rate, simulation / export |
|---|---|---|
| B | 5 / — | 0.0035 / — |
| D | 2 / — | 0.0014 / — |
| E | 8 / 2 | 0.007 / 0.00045 |
| E10 | 2 / 2 | 0.002 / 0.0003 |
| F | 1 / 2 | 0.0008 / 0.0004 |

- `profiles.csv` reports active CPU stacks, sleeping stacks excluded, the
  requested timer interval (1 ms) and buffer status. The buffer holds one
  million instruction pointers. The decoder uses Julia 1.12 Profile metadata
  to remove sleeping samples. Check this layout when upgrading Julia.
  The allocation pass samples a single full phase independently and has no
  CPU buffer limit indicator.
- `frames.csv` assigns self samples to the innermost Julia frame, including
  time inside native callees. It counts each function at each source location
  at most once per stack for inclusive totals. Inclusive rows overlap. File
  names are basenames, and punctuation that would break CSV fields is replaced
  in generated function names.
- `categories.csv` partitions the same stacks without overlap. Each stack
  goes to the first specific operation found walking from the leaf to its
  callers. `queue_calendar` includes the calendar and its binary heap.
  `queue_selection` covers dispatch, rank lookup and choosing among eligible
  occurrences. `queue_setup` covers policy initialization. Inner heap
  operations inside dispatch still count under `queue_calendar`.
  `queue_hash` requires a hash frame under a legacy priority queue operation.
  Other legacy operations use `queue_legacy`. Shared scheduler wrappers use
  `queue_wrapper` if no inner queue frame was identified. A warning about
  missing queue samples means that queue cost is unknown. Snapshot attribution
  uses source lines in `src/market_state.jl`. Collection and sorting share two source lines, so
  stacks without a distinct inner frame stay in a combined bucket. Recheck
  line numbers if the snapshot code moves. Inlining and missing frames limit
  attribution. Export attribution uses the three existing writer functions.
- CPU bytes columns are zero placeholders. For allocations, counts and bytes
  describe **sampled** objects only. Rare large arrays may be missed. Use the
  unprofiled measurements for cumulative allocations and actual runtimes.
- `inference.txt` shows actual argument types, inferred returns and selected
  nonconcrete slots from unoptimized `code_typed` for the live queue, a
  pending message and recipient, recorded containers and runtime depth.
  The queue checks cover head inspection, removal and batch insertion, plus
  individual operations for the backend in the current experiment setup.
  Calendar inference also covers policy construction, `_take!` and
  `_winner`, and the calendar-specific NetTrader calls with a concrete
  model stream bundle. Building the
  inspection policy uses a fresh queue and leaves the simulation RNGs alone.
  An inferred abstract type alone does not quantify dispatch overhead.
