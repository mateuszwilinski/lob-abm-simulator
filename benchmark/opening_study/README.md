# D openings with individual budgets

This study ends immediately after seeding the book. The network, model parameters, account binding and price repair come from the normal D setup. The benchmark never schedules trading. The stored horizon of 72,000 simply matches D. No burn-in is run.

Use [the guarded commands](RUN.md), then run the [independent audit](AUDIT.md) and [seed summaries](SUMMARY.md). Use Python 3.11+ for job control and offline checks, and 64-bit little-endian Julia 1.12.4 with the repository manifest for the experiment. Keep the output outside the checkout. The four-seed pilot and its reverse visit cover all 144 treatment keys twice. The fixture job exercises failed setup, identity checks and reconstruction on separate data.

## Reconstructing a matched opening

The file `study.toml` defines the six policies, including an unrestricted group without a budget, and the 3,000 seed–volume blocks. The design job calls the desktop D graph generator and workload builder. It saves the graph alongside a portable resolved template. The template gives each trader the full default endowment. Each study key overrides only the seed, opening volume and the group's funding fields. B denotes inventory in units, with 100 times B in cash per trader. The B=100 cell retains the default clocks.

For each natural arm, the existing observer reports raw prices and sampled owners. A separate calculation regenerates scalar draws on model roles 15 and 16 using the actual key sampler, checks the next 12 draws from each stream, repairs only two-sided tick collisions, and verifies assignment with integer cents. It protects affordable originals before deferring bids in descending cost and asks in descending size, with ascending ID within each tie. The first funded recipient in each order-specific shuffled list wins. The verifier checks each actual level in FIFO order and each exact account against these expectations. No simulation event or passive receipt is generated.

The common opening fixes the final natural extreme assignment, including its prices and ownership, for every arm. If that donor fails, all six common keys are unavailable. A failed manual reconstruction is a study error. On this grid at most 1,000 unit orders compete for 1,000 owners, each able to cover at least two bids priced at or below 100 and two asks independently, even at B=2. This capacity argument depends on the single eligible group, lot size and price bound.

A configuration alone cannot represent imposed ownership. From the repository root, use the saved design and the `actual` digest on the target common row in `cases.csv`. For example, for seed 24 and volume 100, enter the following in a Julia session launched with `--project=.`.

```julia
include("benchmark/opening_study/OpeningStudy.jl")
design_dir = joinpath(ENV["OUT"], "design")
digest = ENV["ORDER_SHA256"]
opening = OpeningStudy.common(design_dir, 24, 100, "unrestricted", digest)
state, config = opening.state, opening.cfg
@assert state.book.highest_id == 100 && state.params["first_id"] == 101
@assert state.agents[37].orders[53].agent == 37
```

The loader regenerates and checks the donor, then uses a new empty setup for the requested policy and fresh limit handles in ID order through `seed_order!`. It preserves the symbol, raw price bits of the final keys, sizes and original owner links. The empty setup skips the V natural book draws. Their evidence belongs to the donor. The counter, reported volume and other parameters match normal setup, including the historical ID gap. Agent and tie streams are initialized independently of book sampling. Recreate this state on every use. Running ordinary setup again on the returned configuration would discard the imposed ownership.

## Evidence dictionary

Batch outputs are UTF-8 CSVs. The key is seed, volume, regime and method. Blank cells mean unavailable. Ratios are fractions. Prices, totals and account amounts use cents unless explicitly stated. Unit sizes make side counts equal to share quantities.

| File | Contents |
|---|---|
| raw.csv | The 1,000-order draw per seed. Raw price as 16 hex digits of its Float64 word, sampled owner, side before rounding and nearest cent. The shorter raw sample is its prefix. |
| corrections.csv | Final cents for IDs changed by spread repair, keyed by volume. Apply before computing commitments. An order rounding to 100 need not be corrected. |
| moves.csv | Only natural transfers, with ID, quote, sampled and final owner, one-based permutation rank and both degrees. For common books use the extreme donor moves regardless of target funding. |
| cases.csv | Market and ownership statistics, minimum B, deficits, funding pressure, paired changes and actual and reference order hashes. Reassignment and imposition are relative to sampled owners. `changed_*` compares natural with common inside a policy. |
| checks.csv | Draw and account hashes, book stream tails on natural arms, ID counters and account and verification counts. |
| orders.csv, owners.csv | Complete ledgers for (17,0), (24,100) and (30,1000), with one-based FIFO and all owners including idle ones. Unrestricted rows have implied commitments but no account values. |
| rng.csv | For the same examples, checks of future generators against independently seeded streams, without activation. |
| rejects.csv | Classified economic or price exceptions with original diagnostic messages. Unexpected failures stop the job. |
| timing.csv | Elapsed and GC seconds, compilation seconds, cumulative bytes and allocation counts from Julia. Each seed total includes setup, reconstruction, verification, other computations and writing. Inner phases overlap that total. The details phase includes representative stream checks and ledger export. Warm-up is separate. |

SHA-256 uses concatenated little-endian 64-bit integers without headers. Hash the raw price word and sampled owner by ascending order ID. For order hashes use ID, final owner, price in cents, bid flag (1 or 0) and quantity in the same order. The verified symbol is always ABC. FIFO is ascending ID at each side and price, checked against the live queues. Account hashes concatenate free cash, free shares, reserved cash, reserved shares, pending cash and pending shares by ascending owner ID. Generator tails hash scalar UInt64 draws on copies. The agent digest uses three draws for each of the 11 roles in bundle order (1, 2, 4, 5, 3, 6 through 11) by ascending ID. Book and tie tails use 12 draws. No dictionary display or object address enters a digest.
