# IIc analysis on graph D

Use Python 3.11 or later from the source root. Point `COMPACT` at the directory containing the verified, uncompressed `endpoints.csv` and `windows.csv`. The output directory must be separate.

```sh
python3 -B benchmark/asymmetric_funding/test_analysis.py
summary=$(mktemp -d)
python3 -B benchmark/asymmetric_funding/analyze.py "$COMPACT" "$summary"
```

The analysis checks scientific key coverage, incomplete records, primary arithmetic, closing balances against the last window, additive window totals and missing midpoint spells across joins. The separate evidence checks cover provenance and trajectory verification. Output is UTF-8 CSV with LF endings and 12 significant digits for computed real values. Blank measurements are unavailable. A measured zero is 0.

## Time and support

The short study uses the 100 ordered ranks in all eleven arms. The long study uses ranks 1–25 for the first five arms in `study.toml`, including at 72,000. These studies overlap. Use `study=short` at 72,000 and `study=long` at later times to count distinct cumulative outcomes. The same rule applies to the first four windows versus later windows. The long study reuses the same early observations for its baseline. No pilot, validation or retry contributes another observation.

`through` is the final included slot. A `cumulative` row starts at slot 1. A `window` row starts 17,999 slots before its end. Each decision belongs to its processing slot. Invalid-price stops preserve verified periods ending strictly before the stop. Incomplete periods have no observations. For loss details, join to the compact time tables on seed, BC, BS and through. Seek the seed in its original rank position even when a period is missing.

- `planned` counts ranks. `attempted` requires all necessary runs to have been attempted. `complete` requires every period needed by this row. The columns `price_stopped`, `resource_blocked`, `unresolved` and `unattempted` each count a rank at most once. Different causes can overlap across multiple required paths. Arm-level causes are disjoint.
- In paired tables, `undefined` counts complete matches with a zero denominator. `valid` counts defined matches. `missing = planned − valid`. Any unrelated missing arm or future endpoint has no effect on available comparisons.
- `support=available` uses each indicated period independently. Long cumulative rows with `support=common` restrict each outcome and comparison to ranks with all its required arms observed and defined at all four horizons. These sensitivity rows can select different survivors across comparisons.

## Arm levels

In `levels.csv` each eligible seed has equal weight. Compute ratios on individual paths. A zero denominator leaves that ratio missing. Columns starting with `n_` give the number supplying a statistic, except `n_gap` counts paths with any missing midpoint. Columns starting with `sum_` are totals over completed ranks. Simple count fields give per-seed means. Dividing pooled counts can give a different result.

| Outcome | Per-seed value | Units |
|---|---|---|
| F_per_S | followers / sources | processed follower decisions per source |
| X_per_S | X / sources | aggressor-executed shares per source |
| financial_pp | 100 × (U − A) / Q | percent at a level, percentage points in a difference |

Attempts include suppressions. The fields Q, U, A and X give desired, depth-eligible, admitted and executed units. `financial_per_Q` and `depth_per_Q` are fractions (U − A)/Q and (Q − U)/Q. `financial` counts U > A, split into `financial_reduced` for positive A and `financial_suppressed` for zero A. Its rates `per_attempt` and `per_eligible` divide by all attempts and attempts with U > 0. `no_depth` counts U = 0. `mixed` combines depth and financial loss. `missed` measures X_free − X against unconstrained immediate execution on the same book. These losses can overlap.

- `cash_binding`, `inventory_binding` and `financial_binding` count paths with at least one affected buy, sell or either, including on generous sides. `earliest_stop` and `mean_stop` use the first rejection slots of price-stopped paths at this cutoff. The same stop can appear at later cutoffs.
- `sources` and `followers` are attempt counts. `source_X` and `follower_X` partition X exactly on each observed path. Their differences therefore sum to the X difference on identical support. The same holds for `source_X_per_S` and `follower_X_per_S`. Shares per attempt by origin use `source_X_per_S` and `follower_X_per_attempt`. F/S measures activity within the indicated period and cannot identify individual cascades.
- `imbalance_submitted`, `imbalance_A` and `imbalance_X` divide incoming buys minus sells by their sum for positive admissions, admitted shares and aggressor-executed shares. `hub_*_share` divides the 20+ degree group's attempts, constraints or sends by the corresponding total. A zero-binding seed remains in levels and has undefined constraint share.
- `ever` and `repeat` count owners constrained at least once and at least twice in the period. `first_bind` averages the per-path median first binding slot over constrained owners, conditional on any binding. `earliest_bind` averages the first affected slot in each such path. The six `low_*` fractions divide elapsed exposures by 1,000 times the number of slots. Thresholds are strictly below 1 or 5 free shares, or their equivalent free cash at reference price 100. Either includes both.
- At each close, total holdings include reservations once. Reservation fractions divide aggregate reserved by aggregate total assets. Wealth in cents is total cash in cents plus 10,000 times total shares. For holdings h and total H, `*_ss` is the sum of squared owner deviations from H/1,000. Population `*_sd` is √(ss/1,000), in cents for cash and wealth or units for shares. `*_hhi` is the sum of squared owner fractions (h/H)², equal to 1/1,000 plus the squared-deviation sum divided by H². All include idle owners.
- `coverage` is the fraction of final slot states with both quotes. Spread in cents and `mid_price` in price units condition on these slots. `min_mid` averages observed minima and `lowest_mid` gives their minimum. Midpoint sums in the input count half-cents. Depth averages include zero on an absent side. `depth_imbalance` conditions on a nonempty book. `gap_count` and `longest_gap` summarize spells without a midpoint, including zero on fully covered paths. `max_gap` is the longest observed spell in slots. Joined gaps count once even across entirely empty windows.

## Signed comparisons and time changes

In `pairs.csv`, read `comparison` as follows with G = 5000 and b = 100 or 5. All differences use the same seed and donor opening. The long study includes the five b = 100 comparisons and `joint_5`.

| Comparison | Left minus right |
|---|---|
| cash_b | (b,G) − (G,G) |
| inventory_b | (G,b) − (G,G) |
| side_b | (b,G) − (G,b) |
| joint_b | (b,b) − (G,G) |
| interaction_b | [(b,b) − (G,b)] − [(b,G) − (G,G)] |
| wealth10500 | (5,100) − (100,5) |
| wealth20000_cash | (50,150) − (100,100) |
| wealth20000_inventory | (150,50) − (100,100) |
| wealth20000_side | (50,150) − (150,50) |
| vs_G_c_s | remaining arms (c,s) − (G,G) |

`mean_left` and `mean_right` use only ranks supplying that difference. For interactions these are the two bracketed changes. The four `level_*` fields and `cash_change`, `inventory_change` and `joint_change` use the same four-arm support. Cash plus inventory plus interaction must equal joint on that support. Exact rational arithmetic preserves identities and signs before converting to floating point. For simple pairs, `mean_pct_change` averages 100 × (left − right)/right over `valid_pct` nonzero comparators. `pct_change_in_means` divides 100 times the paired mean difference by the paired comparator mean, including comparator zeros unless the mean itself is zero.

In `changes.csv`, the signed observation is the later contrast minus its 72,000 value. `matched` uses only the two indicated times and `common` uses all four. `early_matched` and `late_matched` are the contrast means on that row's support. `early_all` and `late_all` show all available contrasts on the original long cohort at each time with counts `early_valid` and `late_valid`. Changes in the available mean can reflect attrition as well as time.

## Precision

In both paired tables, `mean` averages signed observations. `mcse` divides sample SD by the square root of the valid count and requires at least two observations. Positive, zero and negative counts sum to valid. Fewer than ten valid or ten nonzero observations set `sparse=1`. A nonempty constant vector sets `constant=1`. Neither flag removes observations.

For cumulative primary comparisons and time changes, Python `random.Random(140502)` supplies the short study's 10,000 rows of 100 calls each to `randrange(100)`. An independent `random.Random(140503)` supplies the long study's 10,000 rows of 25 calls each to `randrange(25)`. Index zero selects rank one. Within a study each row selects whole histories for every comparison, outcome and time. Filter missing values inside the draw. `empty_boot` counts rows with no defined observations and `valid_boot` counts retained means. `lo95` and `hi95` are their pointwise 2.5th and 97.5th percentiles. Quartiles and percentile limits interpolate linearly at sorted zero-based index (n−1)p. These intervals describe Monte Carlo uncertainty conditional on graph D and the observations available. They cannot correct path-dependent loss.
