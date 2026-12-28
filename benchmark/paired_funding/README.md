# Paired NetTrader funding study, 1.4e-IIb

[study.toml](study.toml), [design.py](design.py) and [seeds.txt](seeds.txt) specify the sampling frame. The design ID is SHA-256 of those files in the order TOML, seeds, Python, with no separators. All comparisons use the same ordered graph D with graph seed 1. The seven regimes change funding only. Each funded owner receives 100 B cash and B shares, including opening commitments. Unrestricted trading has no ledger and a different market-buy depth rule.

Run from the repository root with little-endian 64-bit Julia 1.12.4 first on PATH, the committed environment and Python 3.11+ on macOS or Linux. Use a new directory outside the checkout. The full study takes hours. Keep the computer awake and the tree fixed for the duration.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
p=benchmark/paired_funding
out=$(mktemp -d)
julia --version
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test(;allow_reresolve=false)'
python3 -B benchmark/opening_study/run.py "$out" design
python3 -B -m unittest discover -s benchmark/funding_dynamics
python3 -B -m unittest discover -s "$p"
julia --startup-file=no --project=. benchmark/funding_dynamics/main.jl fixtures "$out" "$out/checks"
julia --startup-file=no --project=. "$p/test_starts.jl" "$out/design"
python3 -B "$p/run.py" "$out" --pilot
python3 -B "$p/run.py" "$out" --first --resume
python3 -B "$p/run.py" "$out" --resume
python3 -B "$p/verify.py" full "$out" --write
python3 -B "$p/verify.py" full "$out"
python3 -B "$p/verify.py" compact "$out/compact"
```

The pilot replays seven cases through both harnesses. The first block includes the ordinary comparison, the reverse-order repeat and a separate natural extreme repeat. The full pass checks saved hashes before continuing. Use `--resume` on the same invocation after interruption. Never mix versions. The runner uses one writer lock and one Julia process at a time with the opening study guard (90 seconds and 1.5 GiB RSS including compilation). It splits guarded failures into smaller jobs, keeping the failed receipts. If stopped manually, reduce `--batch` before retrying. Verified hashes precede publication, so an interruption between folder renames is recoverable. A run lacking a verified receipt supplies no results. Timings include compilation in each new process. They measure audit cost and include explicit collections between trajectories outside the phase timers.

## Regenerating paths independently

Set `ref` to an existing compact directory. Use a fresh output directory for each example, or add `--resume` for a previously checked directory. The design command is required once per directory.

```sh
t=$(mktemp -d)
python3 -B benchmark/opening_study/run.py "$t" design
python3 -B "$p/run.py" "$t" --select 20813-100-intermediate-common --reference "$ref"
python3 -B "$p/run.py" "$t" --resume --select 20813-100-generous-common 20813-100-intermediate-common --reference "$ref"
python3 -B "$p/run.py" "$t" --resume --block 20813-100 --reference "$ref"
# All paths, including repeat controls. The separate pilot is needed for full verification.
python3 -B "$p/run.py" "$t" --resume --reference "$ref"
```

The physical run ID encodes seed, volume, regime and method. The method is common for an alias. For every block, `starts.jl` regenerates each natural assignment and restores the verified B=2 orders for each common arm. It compares all owner vectors before any reuse. Market-facing order IDs, sides, prices, quantities and FIFO agree within a block. Raw price and sampled owner prefixes agree across volumes. Changes under correction or ownership transfer are allowed. Each execution rebuilds its verified start, including for the ordinary path. The IIa identity includes its whole Julia and TOML code digest, so adding this benchmark changes provenance even if paths agree.

The [IIa observer](../funding_dynamics/README.md) runs intact. It checks every decision against actual events and funding, then reconciles settled accounts at checkpoints and terminal state. It hashes the temporary tape before releasing it. Only the validation sample writes temporary standard CSVs. The ordinary interface exposes the calendar RNG. Model stream continuations are available to the audited path, including independent repeats. See [TABLES.md](TABLES.md) for fingerprints, [ANALYSIS.md](ANALYSIS.md) for contrasts and bootstrap conventions. `verify.py full` checks job receipts and detailed tables and recomputes compact files. `verify.py compact` checks the reduced tables, identities, regression anchors and every paired summary. Julia regeneration remains necessary to inspect live handles, check actual events and reproduce omitted records.
