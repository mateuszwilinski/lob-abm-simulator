# Guarded initialization jobs

From the repository root use Python 3.11+ on macOS or Linux. Put Julia 1.12.4 first on PATH and instantiate the committed project. The launcher checks the Julia version, fixes the Julia and OpenBLAS thread counts at one, and sets `JULIA_LOAD_PATH=@:@stdlib`. The output directory must be outside the repository.

```sh
set -eu
out=$(mktemp -d)
runner=benchmark/opening_study/run.py
python3 -B "$runner" "$out" design
python3 -B "$runner" "$out" pilot
python3 -B "$runner" "$out" repeat
python3 -B "$runner" "$out" fixtures
python3 -B "$runner" "$out" full --batch-size 200
```

The design job builds the ordered graph once. To use an already frozen graph, place it at `$out/frozen.csv` before the design command. Both routes require the same ordered D checksum. The pilot covers seeds 17, 24, 30 and 65. Repeat revisits the same seeds with reversed policy order. Fixtures are separate from the scientific data. Only `full/` contributes results for seeds 1 through 1,000. A fresh Julia process runs each batch. Choose a batch size from the pilot allowing time for compilation. No trading takes place.

## Restart and verify

A nonzero exit stops the sequence. Inspect `jobs/` before retrying. Each attempt has a JSON receipt and a log when launched. The receipt contains the exact Julia arguments with `$OUT` denoting the output directory. Directory names give the first and last seed with zero padding. The receipt holds the exact list.

After the guard and input checks pass, the runner saves a `verified` receipt with the output hashes, renames the `.partial` directory to its final location, then marks the receipt `complete`. If interrupted during publication, rerun the same mode with `--resume`, including for `design`. The runner checks the hashes at whichever location exists and finishes publication without rerunning Julia for that batch. It stops if both locations exist, neither exists, or the files differ. `--check` reports unfinished publication without changing anything.

Earlier failures can leave a `.partial` directory without a verified receipt. Resume retains those files and retries the work. It refuses to adopt unregistered final directories, including those left by older launchers without a verified or complete receipt.

```sh
# For example after a timeout, retry from the first uncompleted seed using smaller batches
python3 -B "$runner" "$out" full --resume --batch-size 25

# Check existing records offline, without starting Julia
python3 -B "$runner" "$out" full --check

# Test interruption and recovery with a small stand-in for the Julia job
python3 -B benchmark/opening_study/test_run.py
```

Use the same mode with `--resume` after an interrupted job. Before continuing, the runner verifies that successful receipts match all published batches of that mode in seed order. It checks every output hash, the design files, the pinned graph digest and the source digest. The source digest covers relative paths and SHA-256 values of Project.toml, Manifest.toml and the Julia and TOML files in src, experiments and benchmark. Changes require a new output directory. Check each mode separately. This check covers the jobs and their files. The scientific audit separately checks the actual study keys, outcomes and accounting.

## Reading the guard records

The limit is 90 seconds and 1.5 GiB peak RSS per job including compilation. The guard checks RSS, system swap-outs and pressure approximately every 0.45 seconds. It stops on critical pressure, five consecutive increases each over 4 MiB or more than 512 MiB of cumulative system swap-outs. Darwin uses the kernel pressure level. Linux marks full memory PSI avg10 of 10% or higher as critical, with less than 256 MiB available as a fallback when PSI is absent. Monitoring faults also stop the job. RSS needs access to `ps`, and Darwin requires `vm_stat` and `sysctl`.

`peak_rss_bytes` is the high-water mark from wait4, in bytes on Darwin and converted from KiB on Linux. `wall_s` is monotonic elapsed time including startup and polling. `sleep_estimate_s` is the wall-clock difference minus monotonic time and can include clock adjustments. `cpu_s` sums user and system process time. Swap and pressure describe the whole machine. Cumulative Julia allocations are a separate quantity.
