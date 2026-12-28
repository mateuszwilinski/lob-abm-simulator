# IIb paired summaries

Run from the candidate source root with Python 3.11 or later. Set `COMPACT` to the directory containing the complete audited `manifest.csv`, `runs.csv`, `origins.csv`, `cells.csv`, `degree.csv`, `windows.csv` and `resources.csv`. Use a separate output directory because several filenames recur.

```sh
python3 -B benchmark/paired_funding/test_analysis.py
summary=$(mktemp -d)
python3 -B benchmark/paired_funding/analyze.py "$COMPACT" "$summary"
```

This step recomputes summaries. It uses the manifest to resolve shared trajectories and requires complete logical and physical run coverage. The offline evidence checks separately verify the inputs and identities. File order follows the design, independent of job order. CSVs use UTF-8, comma separators, LF endings, decimal integers and 12 significant digits for computed statistics. Blanks denote unavailable fields or undefined estimates. Rates are fractions. Multiply a difference of fractions by 100 for percentage points.

## Outcomes and pairing

Each seed carries equal weight within a comparison, conditional on graph D. In compact `runs.csv` and `windows.csv`, S is `sources`, F is `followers`, Q is desired shares, U is desired shares after any funded market-buy depth cap, A is admitted shares and X is executed shares counted on the aggressor side. Compute ratios on each path before taking differences. A zero denominator leaves that value missing.

| Outcome | Numerator | Denominator |
|---|---|---|
| F_per_S | F | S |
| X_per_S | X | S |
| financial_per_Q | U minus A | Q |
| depth_per_Q | Q minus U | Q |
| coverage | two-sided slots | elapsed slots |

The first three are primary. Attempts include suppressions. F counts followers processed through the inclusive cutoff. Sends still queued at that point do not enter F. These totals leave individual cascades unidentified.

In summary `pairs.csv`, filter to volume 100, comparison `D_common` and the three primary outcomes. The 100 seeds supply a separate vector of paired differences for each arm versus generous. `policy=1` identifies unrestricted trading, which also changes market-buy admission.

| Comparison | Per-seed difference |
|---|---|
| D_common | Common arm minus common generous |
| D_natural | Natural arm minus natural generous |
| O | Natural minus common, including identical starts |
| interaction | D_natural minus D_common |
| V_common, V_natural | Level at the indicated volume minus the same method and arm at V=100 |
| V_D_common | D_common at the indicated volume minus D_common at V=100 |

Volume contrasts compare 0 and 1,000 separately to the same 25 seed ranks at 100. They combine changes in spread, depth and commitments. For each outcome and seed the code verifies that the interaction equals O for that arm minus O for generous. Integer and exact rational arithmetic preserve ties and the identity before conversion to floating point. Each X difference must equal the sum of the source and follower X differences. The other decomposition rows show attempts and X per attempt by origin. These differences describe evolving paths, without assigning causal shares.

`n` is the matched design count. `valid` counts defined differences and equals `positive + zero + negative`. `mcse` is sample standard deviation divided by the square root of the valid count and requires at least two observations. `q1`, `median` and `q3` interpolate linearly at zero-based sorted index (n−1)p among defined differences. `iqr` is q3 minus q1. A constant defined vector sets `constant=1`. Fewer than ten valid or fewer than ten nonzero differences set `sparse=1`. These descriptive flags exclude no seeds.

For the primary mean differences, Python's independent `random.Random(140502)` supplies 10,000 rows of 100 calls to `randrange(100)` in row order. Index 0 selects rank 1 in `seeds.txt`. The same matrix indexes every primary contrast. Each index selects the whole seed block. Within each replicate the mean uses defined pairs. Any empty replicate drops out, with the remaining count in `valid_boot`. The pointwise percentile limits `lo95` and `hi95` apply the same interpolation at p=0.025 and 0.975 to the sorted replicate means. No events, owners, methods or windows are sampled separately. This uncertainty measures Monte Carlo precision on the fixed graph.

## Supporting summaries

Except where specified, each entry is the mean of defined run-level values across the indicated seed sample. Columns prefixed `n_` count seeds supporting the corresponding statistic. `sum_` fields are totals across seeds. Dividing totals yields pooled ratios, which can differ from the displayed means.

- **levels.csv** gives primary and depth rates, their raw totals, financial incidence and losses by asset. `n_S` and `n_Q` count positive denominators. `binding` counts seeds with at least one financially constrained attempt, including any in generous. `sum_financial` counts such attempts.
- **signs.csv** counts strictly lower X, strictly fewer F and both relative to generous on the same method. Read `intermediate` for B=100. Each comparison retains ties in its sample.
- **ownership.csv** counts changed starts, total changed orders by side and changed midpoint histories. Fewer than ten changed starts set `sparse=1`. **changed.csv** lists each changed pair with its seed and O differences. `mid_changed` compares hashes of midpoint bits, independently of recipient changes. See the manifest for owner counts. The O rows in **pairs.csv** retain the complete matched sample.
- **origins.csv** splits attempts by source or follower. Full, reduced and suppressed classify admission. None, depth only, cash only, inventory only and mixed classify causes. Mixed combines depth and cash. Financial constraints mean U>A and financial suppressions mean U>0 with A=0. `positive` counts positive-fill aggressors. `self_fills` counts self-matches. `missed` counts same-book immediate units X_free minus X, which can overlap financial losses. `zero_sends_limit` and `zero_sends_market` count direct sends after submissions with no immediate fill. **cells.csv** further splits constraints by order type and side. In all tables `per_attempt` and `per_eligible` divide financially constrained attempts by all attempts and U>0 attempts respectively.
- **degree.csv** uses fixed degree groups 4–5, 6–9, 10–19 and 20+. Read origin `all` for combined activity. Participation, bound share and attempts per owner use the entire group, including idle owners. Within each origin, `attempt_share` divides group attempts by all attempts and `financial_share` divides group constraints by all constraints. `excess` averages their paired difference, financial minus attempt, where defined. `above`, `equal` and `below` compare the shares seed by seed. `undefined` counts seeds with no constraints for that origin, which stay in the other statistics. Read the 20+ group for mild and intermediate to assess how often constraints concentrate there. Time exposure repeats across origins.
- **market.csv** includes two-sided coverage, one-sided and empty fractions, conditional spread in cents, depth at best and all levels including absent sides as zero, and traded shares X. `n_gap` counts paths with missing midpoints. `longest_gap` averages each path's longest missing spell in slots, including zero, and `max_gap` gives the sample maximum. The full-horizon calculation spans window boundaries. `ever` and `repeat` count owners with at least one and two financial constraints respectively. `first_bind` averages the earliest binding slot in each affected run. `low_*` entries divide elapsed owner-slots below 10,000 or 50,000 free cents or below one or five free shares by all owner-slots. Either means one or both assets below threshold. Unrestricted balances are unavailable.
- **windows.csv** covers slots 1–18,000, 18,001–36,000, 36,001–54,000 and 54,001–72,000. Ratios use only counts within that window, even if a follower was triggered earlier. Coverage and time exposure use the final state of each slot. Missing midpoints remain missing.
- **resources.csv** covers funded openings (window 0) and all four closing checkpoints. Asset totals include free and reserved holdings after settlement. Cash and wealth use cents. Reservation fractions use the corresponding total. `wealth_sd_cents` averages within-run population standard deviations across all 1,000 owners, valuing each share at 10,000 cents.
