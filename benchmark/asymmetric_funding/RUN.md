# Running and recovering the IIc experiment

Run from the root of the supplied source on macOS or Linux with Python 3.11+
and little-endian 64-bit Julia 1.12.4. Use the committed manifest. The guard
needs access to `ps` and, on macOS, `vm_stat` and `sysctl`. Run one launcher
at a time on the machine. Keep each evidence directory outside the checkout.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
julia --version
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test(;allow_reresolve=false)'
study=benchmark/asymmetric_funding
python3 -B "$study/test_run.py" -v
python3 -B "$study/design.py"
store="$HOME/LOB-IIc"
mkdir -p "$store"
out=$(mktemp -d "$store/study.XXXXXX")
printf 'Keep this evidence directory for resume and audit\n%s\n' "$out"
python3 -B benchmark/opening_study/run.py "$out" design
```

The design command regenerates workload D. Before launching a trajectory, the
launcher and Julia independently check all three hashes in
`benchmark/funding_dynamics/pilot.toml`. A physical ID contains
`seed-BC-BS-horizon-mode`. Cash is first. Both coordinates, the horizon and
the opening are checked against the generated configuration and donor evidence.
Each ID starts with a fresh book. The continuous long path and its standalone
short control contribute only one scientific first endpoint.

## Selective regeneration

The following commands can run in order in the same shell. The first call
starts the evidence history. Include `--resume` on all subsequent submissions
to this directory. The launcher skips verified IDs and checks their hashes,
including those outside the selection.

```sh
# One short control
python3 -B "$study/run.py" --root "$out" --select 20813-100-100-72000-short

# Mirrored fixed-wealth pair
python3 -B "$study/run.py" --root "$out" --resume --select \
  20813-50-150-72000-short 20813-150-50-72000-short

# Continuous long path and an independently confirmed price rejection
python3 -B "$study/run.py" --root "$out" --resume --batch 1 --select \
  20813-100-100-288000-long 5946-5000-5000-72000-short

# The complete rank 1 block, including reverse-order and intermediate controls
python3 -B "$study/run.py" --root "$out" --resume --batch 2 --select \
  $(python3 -B -c 'from benchmark.asymmetric_funding.design import TASKS; print(*(k for k in TASKS if k.startswith("20813-")))')
```

To compare with a prior detailed evidence directory, supply its path in
`reference`. The following read-only check runs the per-task validator and
compares every selected scientific file with the same ID in `$reference/runs`.
Only `timing.csv` is excluded from that comparison. Local receipt verification
includes timing files. The compact review separately supports comparison to
stored digests when the original detailed directory is unavailable.

```sh
reference="$HOME/LOB-IIc/reference"
python3 -B "$study/run.py" --root "$out" --audit --compare "$reference" --select \
  20813-50-150-72000-short 20813-150-50-72000-short \
  20813-100-100-288000-long 5946-5000-5000-72000-short
```

## Full design and restart

Check resource use in a **separate directory** before the full sweep. Use a
fresh directory for any pilot run with a changed source or protocol.

```sh
pilot=$(mktemp -d "$store/pilot.XXXXXX")
python3 -B benchmark/opening_study/run.py "$pilot" design
python3 -B "$study/run.py" --root "$pilot" --batch 2 --select \
  $(python3 -B -c 'from benchmark.asymmetric_funding.design import TASKS; print(*(k for k in TASKS if k.startswith("20813-") and k.endswith(("-short","-long"))))')
```

Choose the batch size from observed RSS, timings, allocations and throughput.
The example uses the launcher's default ceiling of eight IDs. It can be
lowered on resume. The full command works on a fresh design or after any
partial selection. Reissue it after interruption with the saved `out` path.
Omitting `--select` requests all 1,243 physical IDs including seed 17 and
the validation runs. Only 1,100 seed–arm combinations enter the study.

```sh
python3 -B "$study/run.py" --root "$out" --resume --batch 8 >>"$out/progress.log" 2>&1
python3 -B "$study/run.py" --root "$out" --audit
```

The read-only job audit checks the full receipt history and hashes, validates
each task's detailed tables, and requires every requested ID. Cross-task
opening, prefix, source, control, coverage and statistical comparisons belong
to the study's separate full checker. A completed job can contain a
price-stopped trajectory. Only independently verified closed boundaries
strictly before its failure contribute data.

## Guard, evidence and retries

* The launcher uses the IIb pressure sampler and limits. It measures Julia
  startup through process exit, including compilation and polling. It samples
  RSS and system pressure about every 0.45 seconds and collects final peak RSS
  from `wait4`. Limits are 1,536 MiB, critical pressure level 4, five
  consecutive swap-out increases each over 4 MiB or more than 512 MiB of
  cumulative system swap-outs. Pressure triggers a 20-second cooldown.
  `wall_s` is monotonic elapsed time. `verification_s` measures the subsequent
  Python validation and hashing. Per-task Julia phases are in `timing.csv`.
* Each job starts with a 90-second limit. Interrupted batches split into
  groups of at most half the previous size, rounded up. After a singleton
  resource stop, one automatic retry is allowed. Only a singleton with a
  horizon above 72,000 that exceeded 90 seconds while RSS, pressure and swap
  remained safe gets 360 seconds for that retry. The audit reconstructs the
  allowed deadline and split from the prior receipts. Each retry starts
  fresh. Exhaustion leaves a visible blocker and work continues on other IDs.
* The writer lock covers a single evidence directory. `receipts/NNNNNN.json`
  records inputs, design, environment, source content including analysis,
  ordered IDs, command, guard measurements, log hash and file hashes.
  `$OUT` in the recorded command names the evidence directory. Each receipt
  checksums its contents and links to the previous receipt. Pinning covers
  the Python version, Julia version, committed project and manifest, study,
  tests and supporting source. Resume with identical source and environment.
* If the first receipt write stops before the atomic rename, the worker has
  yet to start. Read-only audit rejects the leftover `NNNNNN.tmp`. An explicit
  `--resume` under the writer lock first checks prior history and published
  outputs. It accepts only one regular, singly linked temporary file at the
  next sequential number, with no corresponding receipt, log or staging area,
  no pending publication and no unexpected files. It moves the file intact
  into a fresh `quarantine-*` directory beside `receipts/`. Its contents
  never enter the receipt chain. The next job reuses the number and starts
  from the verified history.
* An interrupted update can instead leave a temporary file with the same
  number as the final committed `started` or `verified` receipt. After
  validation, locked resume preserves that single regular, singly linked
  file in a fresh `interrupted-update-*` directory. Only the committed JSON
  determines recovery. A `started` job is abandoned and retried. A `verified`
  job finishes publication without another worker. Any additional temporary
  file or a same-number file for another status fails the check.
* The worker writes only inside its own `.partial` directory. Successful
  guard and detailed checks produce a `verified` receipt before atomic
  per-task renames into `runs/`. The launcher records `complete` after the
  last rename. If interrupted between renames, `--resume` rechecks every
  directory at its staged or published location before completing publication.
  `recovered_after` records how many IDs had already moved.
* SIGINT and SIGTERM during execution leave `KeyboardInterrupt` and
  `SystemExit(143)` evidence. A final `started` receipt after abrupt loss
  becomes `abandoned` on resume. Logs and partial files are retained and
  hashed. None of those partial results is published. Unexplained exceptions,
  worker exits and changed evidence stop the launcher and fail the audit.
  Keep the original history intact while investigating.

After a persistent resource blocker, retain the first directory. The following
example retries the affected ID and its short counterpart in isolation with
the same limits. Substitute the corresponding IDs from the failed receipt.
Keep any such recovery separate until the full checks establish identity.

```sh
retry=$(mktemp -d "$store/retry.XXXXXX")
python3 -B benchmark/opening_study/run.py "$retry" design
python3 -B "$study/run.py" --root "$retry" --batch 1 --select \
  20813-100-100-72000-short 20813-100-100-288000-long
```

`test_run.py` sends real SIGINT and SIGTERM to the launcher from disposable
Python workers. It uses shortened test deadlines for one real timeout and
rerun. It also simulates abrupt loss, critical pressure, memory exhaustion,
a validation error and a loss between verified renames. The tests run the
final job audit and compare recovered files against uninterrupted controls.
