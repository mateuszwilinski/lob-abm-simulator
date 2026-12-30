# Opt-in heterogeneous funding review

This directory contains a bounded measurement of the existing exchange. Production still compares the raw Chartist limit forecast with the live midpoint. The isolated variant compares it with the current fundamental only when the live midpoint is missing. Both use a strict greater-than test. The market signal, lag-only cases and all other source lines are unchanged.

Run from a clean checkout or a fresh extraction. Use the committed Julia 1.12.4 environment on a little-endian 64-bit machine, one Julia and BLAS thread, and Python 3.11+ with no external packages. The sequential guard reuses the Mac/Linux IIc sampler. Each output path must be new and outside the source.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
b=benchmark/heterogeneous_funding
w=$(mktemp -d)
julia --version
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test(;allow_reresolve=false)'
python3 -B "$b/variant.py" "$w/variant"
python3 -B "$b/run.py" "$w/tests" --scope tests
python3 -B "$b/run.py" "$w/pair" --scope small
python3 -B "$b/run.py" "$w/four" --scope seed17
python3 -B "$b/run.py" "$w/all" --scope full
python3 -B "$b/compare.py" "$w/all/evidence"
python3 -B "$b/test_analysis.py"
```

The pair is s1 mixed. The four paths are classification seed 17. To check a full comparison against the pristine control, point BASE at an absolute pristine IIc source directory with the reviewed manifest.

```sh
julia --startup-file=no --project="$BASE" "$b/pristine.jl" "$w/all/evidence/pristine.csv"
python3 -B "$b/verify.py" "$w/all/evidence" "$w/all/summary"
```

For a single path the exact underlying commands after generating the variant are

```sh
mkdir "$w/one"
julia --startup-file=no --threads=1 --heap-size-hint=680M --project=. "$b/study.jl" existing 7dacfef1359716911e9c3cff88cbaedccfcbf4b05d5597dfc4626e4b8e1b58a5 "$w/one" s1-17-mixed
julia --startup-file=no --threads=1 --heap-size-hint=680M --project="$w/variant" "$w/variant/$b/study.jl" experimental 286809f31175a8de21adbec9566efefd1cfe0b7c80eddf5e8b28c233f29c6f83 "$w/one" s1-17-mixed
```

## Interpretation and checks

* [Design](design.toml) fixes templates, rule order and seeds. Each run saves its resolved config. The opening table follows order ID. Opening, terminal and trader hashes distinguish the sampled owners, live owners, FIFO state, balances and trader iteration. Slots reflect the book after all decisions and settlement at that time.
* The selection observer reads copies of the actual per-trader streams. Forecast inputs must agree with the corresponding production attempt callback. The clock digest frames start, attempt and chunk records within owner and action in each disjoint block. Each includes issued time, due time, mark count and raw mark bits. Graph-free treatments can have different cancellations and different realized paths despite identical innovations.
* The shadow book admits proposals after applicable cancellations and earlier ladder steps. It reconstructs the event bytes, passive receipts, exact free and reserved balances, pending claims, ownership and price-time priority. Cent runs use integer cents, tick zero uses multiples of 2^-1074. Cross-policy net transfers are positive into individual accounts. Each completed handler checks all small accounts or affected large owners. Each run ends with all owners and FIFO queues checked, plus an independent transfer reconstruction from recorded fills.
* A constraint is covered if free plus the same owner's existing reservation can pay for all depth-eligible units without anticipated credits. This is a fixed-book diagnostic. It does not remove any live orders. See [field definitions](ANALYSIS.md) for all denominators and intervals.
* Each temporary binary trace record contains 11 little-endian signed words (time, owner, action index, sequence, eligible, choice, replies, depth, last ID, highest accepted ID, event count), two best-quote words, then SHA-256 of that handler's events or 32 zero bytes. Action indices follow ACTIONS in observe.jl. Comparisons retain the digest of the common prefix and both first differing records. Model and tie hashes use 12 UInt64 draws on copies of each terminal generator. The ordinary run has no capture. A capture-only repeat verifies private stream continuations.
* Planned F seed 17 runs have separate discarded warm-ups. A guarded process includes compilation, repeats and validation. Timing rows separate setup, simulation and final audit. A rejected nonpositive price requires the exact matching ordinary error. A fresh replay stops before the failing slot with the original fundamental path. Only finished intervals contribute. Resource interruptions retain diagnostic logs and staging. Reruns have new process IDs and no extra statistical weight.

Keep the temporary paths directory local. It contains large traces. Only evidence, summaries, source digests and resource logs are needed for review. These sensitivity runs do not select a new trading policy.
