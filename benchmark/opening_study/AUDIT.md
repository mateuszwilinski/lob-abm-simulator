# Verifying the recorded openings

After the guarded [collection](RUN.md), run these commands from the repository root, with `out` set to the external results directory.

```sh
study=benchmark/opening_study
python3 -B "$study/audit.py" "$out" --pilot --write
python3 -B "$study/audit.py" "$out" --write
```

Omit `--write` to check the existing tables. The pilot requires both the original and the reversed run. The complete audit compares all deterministic pilot rows with the same keys in `full/`, then uses only `full/` for the scientific data. See [summary tables](SUMMARY.md) for seed-level contrasts and denominators.

The standard-library Python check starts with the raw Float64 bit patterns and sampled owners. It determines side, nearest cent, and locks involving both sides at 100.00. It recomputes the original commitments before ownership correction and the minimum B per asset. It checks which orders needed deferral and whether each saved replacement could fund its order in priority order, including the paired graph degrees and a feasibility bound on the recorded rank. It applies the natural extreme assignment to all common arms. The Julia check independently generates the full seeded permutations and verifies the first feasible rank and recipient. Fresh simulation inputs and generator continuations require the Julia rerun. The offline checks compare stored continuation hashes.

For each key the audit rebuilds the order and account hashes, market statistics, concentration, funding pressure and ownership differences. It verifies the representative full ledgers, including FIFO and empty orders at zero volume. Built-in negative controls change a recipient and a quantity and require both substitutions to be detected. The fixed grid guarantees enough capacity for replacements. An economic refusal on this grid stops the audit for investigation. The separate impossible fixture does not enter the grid.

## Owner distributions

`summary/owner_distribution.csv` pools all 1,000 owners on every seed of each volume, regime and method. The pilot equivalent is under `pilot_summary/`. Each owner has equal weight on every seed, including owners with zero orders. Each full funded treatment thus has one million observations per metric. These are descriptive distributions. The independently sampled unit is the seed.

- `orders`, `bid_cents` and `ask_units` are implied commitments from live orders in every arm.
- `reserved_cash_cents`, `free_cash_cents`, `reserved_shares`, `free_shares` and the two reserved fractions describe funded accounts. Unrestricted rows have no defined observations for these metrics (`n=0`, blank statistics).
- `zero` counts zero-valued observations for the named metric. Percentiles use the smallest value with empirical cumulative fraction at least the indicated percentile. The median averages the two central values for even counts.
- Cash, units, IDs and byte digests compare exactly. Derived ratios allow relative differences up to `1e-12` for arithmetic summation order. No tolerance affects funding or an owner choice.
