# Matched NetTrader funding pilot

This standalone benchmark follows individual requests from the book seen at selection through settlement and direct neighbour sends. It runs the standard D model at its original 72,000-unit horizon. The sample deliberately exercises ownership and liquidity edge cases. Keep the four seed and volume blocks separate.

## Run

Use the repository root, Julia 1.12.4 on PATH, the committed environment and Python 3.11+ on macOS or Linux. All output goes to a fresh directory outside the checkout. The Julia code uses the package and its existing dependencies.

```sh
set -eu
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
julia --version
julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate()'
p=benchmark/funding_dynamics
out=$(mktemp -d)
python3 -B benchmark/opening_study/run.py "$out" design
python3 -B "$p/test_runner.py"
python3 -B "$p/test_compare.py"
python3 -B "$p/runner.py" "$out"
python3 -B "$p/audit.py" "$out" --write
python3 -B "$p/compare.py" "$out" --write
python3 -B "$p/performance.py" "$out" --write
```

For the small Julia checks only, use `--stop-after fixtures` on the runner. For one ordinary and audited pair use `--one 17-100-five-common`. Both options start with the D design as above. The single-pair command includes the manifest and fixtures. Check it with the same `--one` option plus `--check`. The three summary scripts require a full pilot.

### Recovery and verification

Run `python3 -B "$p/runner.py" "$out" --resume` after an interruption or a partial pilot. If a batch is too large, reduce `--batch-size` from five to e.g. two. The four timing jobs each keep a complete warm-up and three repetitions together. The runner uses a single writer lock and the existing desktop guard for the entire Julia process including compilation. The limits are 90 seconds, 1.5 GiB RSS, critical pressure or sustained swap activity. Each pair starts twice from scratch. Explicit GC occurs between modes. The full tape is temporary, with only one path held in memory at a time.

Receipts record per-item output hashes and the exact Julia command. The source fingerprint covers Julia and TOML inputs, the guard and launcher. Completion requires verified staging before any publication. A restart can finish the renames after checking the saved digests. A failed or unverified attempt remains in the receipts directory and supplies no results. A batch that failed before verification runs again in full. Do not mix code versions or manually edit a results directory. A missing or ambiguous output after verification needs investigation. The output folder is local trusted input.

Keep `traces/` until all trajectories, retries and first-difference comparisons finish. These files are required for resumption. A compact archive can then omit them and any unpublished partial data. For an offline audit on the compact evidence run the following.

```sh
python3 -B "$p/runner.py" "$out" --check
python3 -B "$p/audit.py" "$out"
python3 -B "$p/compare.py" "$out"
python3 -B "$p/performance.py" "$out"
```

## Design and observations

The seven arms in [pilot.toml](pilot.toml) use the six previously specified funding levels plus B=5. Funded traders start with 100 B cash and B shares each. Common arms restore the final extreme assignment. Natural arms run the selected regime's own opening. The complete 56-key manifest precedes trading. It checks equality before sharing any outcome. Repeats include the extreme empty opening, the distinct five-share starts at volume 1,000 and independent natural factory checks of two shared starts. Only the 40 primary runs enter trajectory summaries.

The audit uses the calendar selection hook before handling, even when the simulation clock still points to an earlier time. It reads the actual sender, action, actor and time. The observer copies the current source or follower generator, draws the original size, any price mark and source side, and checks all source marks and next times against the existing input hook. A missing midpoint triggers 100 only in the proposal calculation. The source digest includes all 3,000 starts, every renewal through the inclusive horizon and the first outstanding time for each clock. It hashes seven little-endian UInt64 words per record sorted by owner, clock family and ordinal. These are owner, family (limit 1, market 2, cancel 3, plus 8 for a buy), ordinal (0 at start), time, next time and the Float64 bits of size and price innovations with absent fields set to zero.

The cent-grid reference walks eligible passive orders in price and FIFO order. It reads only enough lots to cover demand, scanning price keys for the next eligible level when necessary. It uses pre-decision free resources. Admit a funded market buy up to displayed asks and then cash. Market sells can expire on an empty bid side, as can unrestricted buys on an empty ask side. Debit fills at passive prices and value a resting remainder at its limit. Check every passive update in emission order, including self-fills. For an independent check, match all nine event fields and reconstruct actual admission from the fills and incoming remainder. The sign digest (sign_hash) takes one signed byte per positive aggressor in decision order, −1 for buy and +1 for sell.

Sends are the number of additions reported after the action less one source renewal if applicable and one immediate update per fill. They must match processed followers plus future followers at cutoff. Each suppression still uses an attempted ID. A submitted action without any fills can send. The diagnostics count these operational outcomes without classifying cascades.

- [Opening, hashes and first differences](design.md)
- [Ledger reconciliation, thresholds and market exposure](accounts.md)
- [Data dictionary and independent checks](AUDIT.md)
- [Timing and resource conventions](performance.md)
